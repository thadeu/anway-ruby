# frozen_string_literal: true

require 'json'
require 'uri'

module Anway
  # Same operations as the anway-go client. It is safe for concurrent use.
  class Client
    DEFAULT_URL = 'tcp://127.0.0.1:7419'
    DEFAULT_PORT = 7419
    FETCH_WAIT = 2

    # A command that loses its connection goes again on a new one for up to
    # reconnect_timeout seconds. When a reused pooled socket was dead, up to
    # STALE_RESENDS resends go at once, because an old socket is the usual
    # cause. Each next resend waits RECONNECT_BASE seconds, twice as long each
    # time, with jitter, up to RECONNECT_MAX_DELAY seconds. A nil or negative
    # reconnect_timeout sends no command again.
    RECONNECT_TIMEOUT = 30
    STALE_RESENDS = 3
    RECONNECT_BASE = 0.1
    RECONNECT_MAX_DELAY = 2

    # The reason of the server for a jid that it already has.
    DUPLICATE = 'already exists'

    # The most jobs that one PUSHB takes, and the most events that one
    # PUBLISHB takes.
    MAX_BULK = 1000

    Endpoint = Data.define(:host, :port, :password, :tls)

    # The BEAT reply: the state (nil, "quiet", or "terminate"), and the thread
    # count that the server wants, or nil.
    Heartbeat = Data.define(:state, :concurrency)

    # The PUBLISH reply: the event id, the number of copies, and true when the
    # server already had an event with this id.
    Published = Data.define(:event, :jobs, :duplicate)

    # One result of a PUBLISHB: as Published, and the reason in error when the
    # server refused the event.
    PublishResult = Data.define(:event, :jobs, :duplicate, :error)

    # A blank URL uses ANWAY_URL, then the local default.
    # async has the options of Anway::Pusher, for push_async.
    # idle_timeout: seconds after which an unused pooled connection is opened
    # again before use (nil keeps it). reconnect_timeout: see
    # RECONNECT_TIMEOUT.
    def initialize(url = nil, pool_size: 8, timeout: 10, tls: nil, wid: nil, labels: [], identity: {}, async: {},
                   idle_timeout: Pool::DEFAULT_IDLE_TIMEOUT, reconnect_timeout: RECONNECT_TIMEOUT)
      @endpoint = parse_url(url || ENV.fetch('ANWAY_URL', nil) || DEFAULT_URL)
      @timeout = timeout
      @wid = wid
      @async = async
      @pusher_lock = Mutex.new
      @reconnect_timeout = reconnect_timeout
      @reconnects = 0
      @reconnects_lock = Mutex.new

      @pool = Pool.new(pool_size, idle_timeout: idle_timeout) do
        Connection.new(@endpoint, timeout: timeout, tls: tls, wid: wid, labels: labels, identity: identity)
      end
    end

    # Sends the jobs of push_async first, for at most the close_timeout of
    # the pusher.
    def close
      @pusher&.close
      @pool.close
    end

    # Hands the job to the pusher of this client and returns its jid at once.
    # The pusher sends the jobs with PUSHB in the background. See
    # Anway::Pusher for the options, the errors, and what a crash loses.
    def push_async(job)
      pusher.push(job)
    end

    # Waits until the server has the jobs of push_async. Returns false when
    # the timeout ends first.
    def flush(timeout = nil)
      return true unless @pusher

      timeout ? @pusher.flush(timeout) : @pusher.flush
    end

    # The calls that succeeded on a new connection after a connection loss.
    # A worker compares it with its last value to know that it must send its
    # subscriptions and cron entries again.
    def reconnects
      @reconnects_lock.synchronize { @reconnects }
    end

    def pusher
      @pusher_lock.synchronize { @pusher ||= Pusher.new(self, **@async) }
    end

    # Raises NotUnique when a unique lock blocks the job. After a lost
    # connection the push goes again with the same jid. When the server
    # already has that jid then, the first send went in, so it is not an
    # error. A NotUnique after a resend is raised: the client can not tell
    # if the lock is of the first send or of another job.
    def push(job)
      resent = false

      begin
        call('PUSH', job.to_h, on_resend: -> { resent = true })
      rescue ServerError => e
        raise unless resent && e.message.include?(DUPLICATE)
      end

      job.jid
    end

    # Sends up to MAX_BULK jobs with one PUSHB. A refused job, such as a
    # duplicate jid or a unique lock, does not stop the others. Returns the
    # reason for each refused job by jid, or {} when all jobs are in. More
    # than MAX_BULK jobs raise ArgumentError before the send.
    def push_bulk(jobs)
      jobs = jobs.to_a

      raise ArgumentError, "a bulk push has at most #{MAX_BULK} jobs, not #{jobs.size}" if jobs.size > MAX_BULK

      return {} if jobs.empty?

      resent = false
      failures = JSON.parse(call('PUSHB', jobs.map(&:to_h), on_resend: -> { resent = true }))

      return failures unless resent

      failures.reject { |_jid, reason| reason.to_s.include?(DUPLICATE) }
    end

    # Returns the next job, or nil when no job arrives in about 2 seconds.
    def fetch(*queues)
      reply = call('FETCH', queues.join(' '), wait: FETCH_WAIT)

      reply && Job.from_hash(JSON.parse(reply))
    end

    def ack(jid)
      call('ACK', { jid: jid })

      true
    end

    def fail(jid, errtype:, message:, backtrace: [])
      call('FAIL', { jid: jid, errtype: errtype, message: message, backtrace: backtrace })

      true
    end

    # Returns nil, "quiet", or "terminate".
    def beat(current_state = nil)
      heartbeat(current_state).state
    end

    # Sends BEAT with the thread count of the worker, so the server can ask for
    # another count. Returns a Heartbeat. resend: false raises the first
    # connection error, for a caller that has its own retry loop.
    def heartbeat(current_state = nil, concurrency: nil, resend: true)
      payload = { wid: @wid, current_state: current_state, concurrency: concurrency }.compact
      reply = call('BEAT', payload, resend: resend)

      return Heartbeat.new(state: nil, concurrency: nil) if reply == 'OK'

      data = JSON.parse(reply)

      Heartbeat.new(state: data['state'], concurrency: data['concurrency'])
    end

    # Lets the client hold size connections at once, for a worker that adds
    # threads.
    def grow_pool(size)
      @pool.grow(size)
    end

    def info
      JSON.parse(call('INFO'))
    end

    def queue_sizes
      info.dig('faktory', 'queues') || {}
    end

    def pause_queues(*queues)
      queue_command('PAUSE', queues)
    end

    def resume_queues(*queues)
      queue_command('RESUME', queues)
    end

    def remove_queues(*queues)
      queue_command('REMOVE', queues)
    end

    # The command is "kill", "discard", "requeue", or "clear".
    # The target is "retries", "scheduled", or "dead".
    def mutate(command, target, event: nil, jids: nil, regexp: nil)
      filter = { jobtype: event, jids: jids, regexp: regexp }.compact

      call('MUTATE', { cmd: command, target: target, filter: filter })

      true
    end

    # Sends one event to each subscription of the topic. With an id, a second
    # publish of the same id within unique_for seconds makes no job, and the
    # reply has duplicate true. Returns a Published.
    def publish(topic, args = [], id: nil, unique_for: nil, custom: nil)
      data = JSON.parse(call('PUBLISH', event_payload(topic, args, id: id, unique_for: unique_for, custom: custom)))

      Published.new(event: data['event'], jobs: data['jobs'], duplicate: data['duplicate'] == true)
    end

    # Sends up to MAX_BULK events with one PUBLISHB, and the server saves them
    # in one write. Each event is a hash with topic: and args:, and the
    # options of publish (id:, unique_for:, custom:). Returns one
    # PublishResult for each event, in the same order. A refused event, such
    # as a bad topic, has error, and does not stop the others. More than
    # MAX_BULK events raise ArgumentError before the send.
    def publish_bulk(events)
      events = events.to_a

      raise ArgumentError, "a bulk publish has at most #{MAX_BULK} events, not #{events.size}" if events.size > MAX_BULK

      return [] if events.empty?

      payload = events.map do |event|
        event_payload(event.fetch(:topic), event.fetch(:args, []), **event.slice(:id, :unique_for, :custom))
      end

      JSON.parse(call('PUBLISHB', payload)).map do |data|
        PublishResult.new(event: data['event'], jobs: data['jobs'], duplicate: data['duplicate'] == true, error: data['error'])
      end
    end

    # Each event of the topic makes one job in queue, with event as its job
    # type. A second call with the same topic, queue, and event sets new retry
    # and reserve_for.
    def subscribe(topic, queue:, event:, retry: nil, reserve_for: nil)
      options = { retry: binding.local_variable_get(:retry), reserve_for: reserve_for }

      call('SUBSCRIBE', { topic: topic, queue: queue, jobtype: event, **options }.compact)

      true
    end

    # A missing subscription is not an error.
    def unsubscribe(topic, queue:, event:)
      call('UNSUBSCRIBE', { topic: topic, queue: queue, jobtype: event })

      true
    end

    # Replaces all cron entries of the tag on the server, so an entry that is
    # not in entries goes away. No entries removes the tag. Each entry is a
    # hash in the format of Anway::Cron. A bad schedule or an entry with no
    # job type raises ServerError, and then nothing changes.
    def schedule(tag, entries)
      call('SCHEDULE', { tag: tag, entries: Cron.entries(entries.to_a) })

      true
    end

    # Removes all cron entries of the tag. A missing tag is not an error.
    def unschedule(tag)
      call('UNSCHEDULE', { tag: tag })

      true
    end

    def batch_new(success: nil, complete: nil, parent_bid: nil, description: nil)
      definition = {
        success: success&.to_h, complete: complete&.to_h, parent_bid: parent_bid, description: description
      }.compact

      call('BATCH', "NEW #{JSON.generate(definition)}")
    end

    def batch_open(bid)
      call('BATCH', "OPEN #{bid}")

      true
    end

    def batch_commit(bid)
      call('BATCH', "COMMIT #{bid}")

      true
    end

    def batch_status(bid)
      JSON.parse(call('BATCH', "STATUS #{bid}"))
    end

    def track_get(jid)
      JSON.parse(call('TRACK', "GET #{jid}"))
    end

    def track_set(jid, percent: nil, desc: nil, reserve_until: nil)
      update = { jid: jid, percent: percent, desc: desc, reserve_until: reserve_until&.to_time&.utc&.iso8601(9) }

      call('TRACK', "SET #{JSON.generate(update.compact)}")

      true
    end

    private

    # The argument of PUBLISH, and of each event of PUBLISHB.
    def event_payload(topic, args, id: nil, unique_for: nil, custom: nil)
      Job.validate_args!(args)

      { topic: topic, args: args, id: id, unique_for: unique_for, custom: custom&.transform_keys(&:to_s) }.compact
    end

    def queue_command(action, queues)
      call('QUEUE', "#{action} #{queues.join(' ')}")

      true
    end

    # A lost connection (EOF, reset, TLS error, timeout, failed handshake)
    # closes that connection, and the command goes again on a new one. A reply
    # of the server, such as -ERR or NOTUNIQUE, is never resent.
    def call(verb, argument = nil, wait: 0, on_resend: nil, resend: true)
      deadline = resend ? reconnect_deadline : nil
      resent = false
      stale = 0
      failures = 0

      begin
        reused = false

        result = @pool.with(timeout: @timeout) do |connection, pooled|
          reused = pooled

          connection.command(verb, argument, wait: wait)
        end

        @reconnects_lock.synchronize { @reconnects += 1 } if resent

        result
      rescue PoolTimeout
        raise
      rescue ConnectionError
        raise unless deadline

        if reused && stale < STALE_RESENDS
          stale += 1
        else
          pause = backoff(failures)
          failures += 1

          raise if monotonic + pause > deadline

          sleep(pause)
        end

        resent = true
        on_resend&.call

        retry
      end
    end

    # nil when resends are off.
    def reconnect_deadline
      return nil if @reconnect_timeout.nil? || @reconnect_timeout.negative?

      monotonic + @reconnect_timeout
    end

    # Half of the step, plus a random part of the other half.
    def backoff(failures)
      step = [RECONNECT_BASE * (2**failures), RECONNECT_MAX_DELAY].min

      (step / 2) + (rand * step / 2)
    end

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def parse_url(url)
      uri = URI.parse(url)

      raise ArgumentError, "unsupported scheme: #{uri.scheme}" unless %w[tcp tcp+tls].include?(uri.scheme)

      password = uri.password && URI.decode_www_form_component(uri.password)

      Endpoint.new(host: uri.hostname, port: uri.port || DEFAULT_PORT, password: password, tls: uri.scheme == 'tcp+tls')
    end
  end
end
