# frozen_string_literal: true

require 'securerandom'

module Anway
  # Runs jobs until stop, or until the server sends terminate.
  #
  # After quiet, the runner stops fetching and stays alive. At a stop, running
  # jobs get `timeout` seconds to finish. Then Anway::Shutdown is raised in them,
  # and they get `cancel_grace` seconds to return. Jobs that still run then fail.
  class Runner
    BEAT_INTERVAL = 15
    ERROR_PAUSE = 1
    REGISTER_MAX_PAUSE = 30
    EMPTY_FETCH_MINIMUM = 0.2
    BACKTRACE_LINES = 30
    DEFAULT_RETRY = 25

    attr_reader :wid

    # The console shows the worker as hostname:pid with its tag. A nil
    # hostname uses the machine name. name, when set, is the label that the
    # console shows in place of hostname:pid. It is only a label. The server can change the thread count
    # in a BEAT reply, up to limit, such as the database pool size. autoscale,
    # as { max: n } or { min: n, max: n }, starts the worker with autoscale on.
    # subscriptions is a list of Worker::Subscription. The default is the
    # subscriptions of all registered job classes, read at run.
    #
    # cron is a list of cron entries (Anway::Cron). The default is the entries
    # of all registered job classes, read at run. The runner sends them in one
    # SCHEDULE with cron_tag, which is tag by default. With entries and no
    # cron_tag, run raises ArgumentError: a default tag could join the entries
    # of two apps on one server.
    def initialize(queues: ['default'], concurrency: 10, timeout: 25, cancel_grace: 5, labels: [],
                   hostname: nil, tag: nil, name: nil, autoscale: nil, limit: nil, subscriptions: nil,
                   cron: nil, cron_tag: tag, beat_interval: BEAT_INTERVAL, url: nil, logger: Anway.config.logger)
      @queues = Queues.new(queues)
      @subscriptions = subscriptions
      @cron = cron
      @declared = nil
      @declare_lock = Mutex.new
      @cron_tag = cron_tag
      @concurrency = concurrency
      @limit = limit
      @timeout = timeout
      @cancel_grace = cancel_grace
      @beat_interval = beat_interval
      @logger = logger
      @wid = SecureRandom.hex(12)
      @fetching = Thread::Queue.new
      @stopped_beat = Thread::Queue.new
      @events_reader, @events_writer = IO.pipe
      @running = {}
      @lock = Mutex.new
      @processors = []
      @retiring = 0

      @client = Client.new(
        url || Anway.config.url,
        pool_size: concurrency + 1,
        timeout: Anway.config.timeout,
        tls: Anway.config.tls,
        wid: @wid,
        labels: ['ruby', *labels],
        identity: {
          hostname: hostname, tag: tag, name: name, queues: @queues.names, concurrency: concurrency,
          autoscale: autoscale, max_concurrency: limit
        },
        **Anway.config.connection_options
      )
    end

    # Safe in a signal handler.
    def stop
      signal('s')
    end

    # Safe in a signal handler.
    def quiet
      signal('q')
    end

    # Safe in a signal handler.
    def dump
      signal('d')
    end

    # The first beat reports the threads, so the server can scale the worker
    # at once. The subscriptions and the cron entries go to the server before
    # the first fetch.
    def run
      @cron_entries = cron_entries

      return shutdown_beat(nil) unless register

      @lock.synchronize { @processors = Array.new(@concurrency) { start_processor } }

      beat_thread = start_beat

      @logger.info("anway started queues=#{@queues.names.join(',')} concurrency=#{@concurrency}")

      wait_for_stop
      shutdown
      shutdown_beat(beat_thread)
    ensure
      @client.close
    end

    private

    def shutdown_beat(thread)
      @stopped_beat.close
      thread&.join
    end

    # Sends the first beat, the subscriptions, and the cron entries. While the
    # server can not be reached, it tries again forever, with a wait that
    # grows to REGISTER_MAX_PAUSE seconds. Returns false when a stop comes
    # first. A reply of the server, such as a bad cron entry, is raised.
    def register
      pause = ERROR_PAUSE

      loop do
        # The loop has its own wait, and logs each failed try at once.
        @client.heartbeat(nil, concurrency: @concurrency, resend: false)

        @declare_lock.synchronize { declare }

        return true
      rescue ConnectionError => e
        @logger.warn("anway can not reach the server, next try in #{pause}s: #{e.message}")

        return false if stop_requested?(pause)

        pause = [pause * 2, REGISTER_MAX_PAUSE].min
      end
    end

    # Waits up to seconds for a signal. A stop returns true, and quiet or dump
    # do their work.
    def stop_requested?(seconds)
      return false unless @events_reader.wait_readable(seconds)

      case @events_reader.read_nonblock(1)
      when 's' then return true
      when 'q' then stop_fetching
      when 'd' then dump_threads
      end

      false
    end

    def signal(letter)
      @events_writer.write_nonblock(letter, exception: false)
    end

    # Sends the subscriptions and the cron entries. Both are idempotent.
    # Call it with @declare_lock held.
    def declare
      reconnects = @client.reconnects

      subscribe_all
      schedule_all(@cron_entries)

      @declared = reconnects
    end

    # After a call went through on a new connection, the server can be a new
    # one that lost its data, so the worker sends its subscriptions and cron
    # entries again before the next fetch or at the next beat.
    def redeclare
      return if @client.reconnects == @declared

      @declare_lock.synchronize do
        next if @client.reconnects == @declared

        @logger.info('anway reconnected, sends the subscriptions and the cron entries again')

        declare
      end
    end

    # A failed declare must not lose the state of the beat reply. The next
    # beat or fetch tries again.
    def redeclare_after_beat
      redeclare
    rescue StandardError => e
      @logger.warn("anway could not send the subscriptions and the cron entries again: #{e.message}")
    end

    # SUBSCRIBE is idempotent, so each start sends all subscriptions. A
    # subscription queue that the worker does not fetch gets copies that wait.
    def subscribe_all
      (@subscriptions || Worker.subscriptions).each do |subscription|
        @client.subscribe(
          subscription.topic,
          queue: subscription.queue,
          event: subscription.event,
          retry: subscription.retry,
          reserve_for: subscription.reserve_for
        )

        @logger.info("anway subscribed topic=#{subscription.topic} queue=#{subscription.queue} event=#{subscription.event}")

        next if @queues.names.include?(subscription.queue)

        @logger.warn("anway does not fetch queue #{subscription.queue}, so the events of topic #{subscription.topic} wait there. Add the queue to queues.")
      end
    end

    def cron_entries
      entries = @cron || Worker.cron_entries

      return entries if entries.empty? || @cron_tag

      raise ArgumentError, 'anway has cron entries but no tag: set tag in config/anway.yml, ANWAY_TAG, or --tag. ' \
                           'The server keeps the cron entries of each tag.'
    end

    # SCHEDULE replaces the entries of the tag, so an entry that the app
    # removed goes away. With no entries, the runner sends nothing, so it does
    # not remove the entries that another process sent for the tag.
    def schedule_all(entries)
      return if entries.empty?

      @client.schedule(@cron_tag, entries)

      @logger.info("anway scheduled tag=#{@cron_tag} cron=#{entries.size}")

      entries.each do |entry|
        queue = entry.dig('job', 'queue') || 'default'

        next if @queues.names.include?(queue)

        @logger.warn("anway does not fetch queue #{queue}, so the cron jobs #{entry.dig('job', 'type')} wait there. Add the queue to queues.")
      end
    end

    def wait_for_stop
      loop do
        @events_reader.wait_readable

        case @events_reader.read_nonblock(1)
        when 's' then return
        when 'q' then stop_fetching
        when 'd' then dump_threads
        end
      end
    end

    def dump_threads
      Thread.list.each { |thread| @logger.info("#{thread.inspect}\n#{thread.backtrace&.first(10)&.join("\n")}") }
    end

    def stop_fetching
      @fetching.close
    end

    def fetching?
      !@fetching.closed?
    end

    def pause(seconds)
      @fetching.pop(timeout: seconds)
    end

    def start_beat
      Thread.new do
        state = nil

        until @stopped_beat.closed?
          @stopped_beat.pop(timeout: @beat_interval)

          break if @stopped_beat.closed?

          state = beat(state)
        end
      end
    end

    def beat(state)
      reply = @client.heartbeat(state, concurrency: @concurrency)

      redeclare_after_beat

      # A new count goes to the server at once, not at the next beat, so the
      # console shows the threads that run, and the next autoscale step starts
      # from them.
      @client.heartbeat(state, concurrency: @concurrency) if reply.concurrency && resize(reply.concurrency)

      case reply.state
      when 'quiet'
        quiet

        'quiet'
      when 'terminate'
        stop

        state
      else
        state
      end
    rescue StandardError => e
      @logger.warn("beat failed: #{e.message}")

      state
    end

    # Starts threads, or asks threads to stop after their job. A stop that is
    # still pending is canceled first, so the count is right at once. Returns
    # true when the count changed.
    def resize(size)
      return unless size.is_a?(Integer) && size.positive? && fetching?

      size = [size, @limit].min if @limit

      @lock.synchronize do
        change = size - @concurrency

        return if change.zero?

        if change.positive?
          kept = [@retiring, change].min

          @retiring -= kept
          @client.grow_pool(size + 1)
          @processors.select!(&:alive?)
          (change - kept).times { @processors << start_processor }
        else
          @retiring -= change
        end

        @concurrency = size
      end

      @logger.info("anway threads=#{size}")

      true
    end

    def retire?
      @lock.synchronize do
        return false unless @retiring.positive?

        @retiring -= 1

        true
      end
    end

    # Shutdown stays pending outside perform, so it cannot break a report.
    def start_processor
      Thread.new do
        Thread.handle_interrupt(Shutdown => :never) { process_loop }
      end
    end

    # A fetch in progress is not canceled, because its reply can hold a job.
    def process_loop
      while fetching? && !retire?
        started = monotonic
        job = fetch_next

        if job
          process(job)
        elsif monotonic - started < EMPTY_FETCH_MINIMUM
          pause(EMPTY_FETCH_MINIMUM)
        end
      end
    end

    def fetch_next
      redeclare

      @client.fetch(*@queues.order)
    rescue StandardError => e
      @logger.warn("fetch failed: #{e.message}")
      pause(ERROR_PAUSE)

      nil
    end

    def process(job)
      @lock.synchronize { @running[job.jid] = { job: job, thread: Thread.current } }

      error = perform(job)

      return unless claim(job.jid)

      report(job, error)
    end

    def perform(job)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      tagged(job) { Thread.handle_interrupt(Shutdown => :immediate) { Executor.call(job) } }

      @logger.info("anway done   #{job_label(job)} #{elapsed(started)}ms")

      nil
    rescue Exception => e # rubocop:disable Lint/RescueException
      unless e.is_a?(Shutdown)
        @logger.warn("anway failed #{job_label(job)} try=#{try_of(job)} #{e.class}: #{e.message} (#{after_failure(job)}) #{elapsed(started)}ms")

        notify_error(e, job)
      end

      e
    end

    # While a job runs, every line of a tagged logger (Rails.logger, and with
    # it Active Record) carries the job. Tags are per thread, so jobs on two
    # threads keep their own. A logger without tags, or an error in it, never
    # stops the job.
    def tagged(job, &block)
      logger = Anway.config.logger

      return yield unless Anway.config.log_tags && logger.respond_to?(:tagged)

      logger.tagged("anway #{job_label(job)} try=#{try_of(job)}", &block)
    end

    def job_label(job)
      wrapped = job.custom.is_a?(Hash) ? job.custom['wrapped'] : nil

      "#{wrapped || job.type} jid=#{job.jid}"
    end

    def try_of(job)
      job.failure.is_a?(Hash) ? job.failure['retry_count'].to_i + 2 : 1
    end

    # What the server does with this failure (job-lifecycle.md): retry while
    # retries are left, then dead; retry 0 discards, retry -1 goes to dead.
    def after_failure(job)
      retries = job.retry.nil? ? DEFAULT_RETRY : job.retry.to_i

      return 'discarded' if retries.zero?
      return 'dead' if retries.negative? || try_of(job) > retries

      'retry'
    end

    def elapsed(started) = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round

    def notify_error(error, job)
      Anway.config.error_handlers.each { |handler| handler.call(error, job) }
    rescue StandardError => e
      @logger.error("error handler failed: #{e.message}")
    end

    def claim(jid)
      @lock.synchronize { !@running.delete(jid).nil? }
    end

    def report(job, error)
      if error
        @client.fail(
          job.jid,
          errtype: error.class.name,
          message: error.message,
          backtrace: error.backtrace&.first(BACKTRACE_LINES) || []
        )
      else
        @client.ack(job.jid)
      end
    rescue Error => e
      @logger.warn("job report failed, the reservation will expire jid=#{job.jid}: #{e.message}")
    end

    def shutdown
      stop_fetching if fetching?

      return if join_processors(@timeout)

      running.each { |entry| entry[:thread].raise(Shutdown, 'the worker is stopping') }

      return if join_processors(@cancel_grace)

      running.each { |entry| abandon(entry) }
    end

    def running
      @lock.synchronize { @running.values }
    end

    def abandon(entry)
      job = entry[:job]

      return unless claim(job.jid)

      @logger.warn("job did not stop jid=#{job.jid} event=#{job.type}")

      entry[:thread].kill

      report(job, Shutdown.new('the worker stopped before the job finished'))
    end

    def join_processors(limit)
      deadline = monotonic + limit

      threads = @lock.synchronize { @processors.dup }

      threads.all? { |thread| thread.join([deadline - monotonic, 0].max) }
    end

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
