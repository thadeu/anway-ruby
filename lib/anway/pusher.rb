# frozen_string_literal: true

module Anway
  # Sends the jobs of push_async in the background, with one PUSHB for each
  # batch. A request hands its job over and goes on, so it does not wait for
  # the synced write of the server. See "Async push" in docs/dev/clients.md of
  # the server.
  #
  # The jobs in a pusher are only in memory: a process that dies before the
  # flush (kill -9, out of memory) loses them. A normal exit flushes them.
  class Pusher
    DEFAULTS = { batch: 100, linger: 0.005, max_pending: 10_000, retries: 3, close_timeout: 5 }.freeze

    # The wait before the first retry. Each next retry waits twice as long.
    BACKOFF = 0.1

    # The reason of the server for a jid that it already has.
    DUPLICATE = 'already exists'

    attr_reader :options

    # on_error is called with the jobs and the reason, for jobs that the server
    # refused and for jobs whose retries ended. The default writes them to the
    # logger, with the job JSON, so a human can push them again.
    def initialize(client, on_error: nil, logger: nil, **options)
      Options.check!(options, DEFAULTS.keys)

      @client = client
      @options = DEFAULTS.merge(options)
      @on_error = on_error
      @logger = logger

      check_batch!

      @lock = Mutex.new
      @drained = ConditionVariable.new
      @closed = false

      reset
    end

    # Puts the job in the pusher and returns its jid. When max_pending jobs
    # wait, it sends the job with PUSH and waits for it, so memory stays small.
    def push(job)
      job.to_h

      sync = @lock.synchronize do
        raise Closed if @closed

        reset unless @pid == Process.pid

        next true if @pending >= @options[:max_pending]

        @pending += 1
        @queue << job

        start

        false
      end

      @client.push(job) if sync

      job.jid
    end

    # The jobs that wait for a send, and the jobs of the send in progress.
    def pending
      @lock.synchronize { @pid == Process.pid ? @pending : 0 }
    end

    # Waits until the server has all jobs that wait now. Returns false when
    # the timeout ends first.
    def flush(timeout = @options[:close_timeout])
      deadline = monotonic + timeout

      @lock.synchronize do
        while @pid == Process.pid && @pending.positive?
          left = deadline - monotonic

          return false unless left.positive?

          @drained.wait(@lock, left)
        end
      end

      true
    end

    # Sends the jobs that wait, then stops the pusher. A push after close
    # raises Closed. Returns false when jobs still wait at the timeout.
    def close(timeout = @options[:close_timeout])
      queue, thread = @lock.synchronize do
        return true if @closed

        @closed = true

        return true unless @pid == Process.pid

        [@queue, @thread]
      end

      queue.close
      thread&.join(timeout)

      left = pending

      log(:error, "[anway] async push closed with #{left} jobs not sent") if left.positive?

      left.zero?
    end

    private

    def check_batch!
      batch = @options[:batch]

      return if batch.is_a?(Integer) && batch.between?(1, Client::MAX_BULK)

      raise ArgumentError, "batch must be 1 to #{Client::MAX_BULK}, not #{batch.inspect}"
    end

    # A forked process starts with no jobs and no thread. The jobs of the
    # parent stay with the parent.
    def reset
      @pid = Process.pid
      @queue = Thread::Queue.new
      @pending = 0
      @thread = nil
    end

    def start
      return if @thread&.alive?

      queue = @queue

      @thread = Thread.new { run(queue) }
      @thread.name = 'anway-pusher'
    end

    def run(queue)
      while (first = queue.pop)
        batch = collect(queue, first)

        begin
          send_batch(batch)
        rescue StandardError => e
          report(batch, "#{e.class}: #{e.message}")
        ensure
          sent(batch.size)
        end
      end
    end

    # Takes jobs until the batch is full or linger has passed since the first.
    def collect(queue, first)
      batch = [first]
      deadline = monotonic + @options[:linger]

      while batch.size < @options[:batch]
        job = queue.pop(timeout: [deadline - monotonic, 0].max)

        break unless job

        batch << job
      end

      batch
    end

    def send_batch(batch)
      attempt = 0

      begin
        failures = @client.push_bulk(batch)
      rescue ServerError => e
        return report(batch, e.message)
      rescue Error, IOError, SystemCallError => e
        attempt += 1

        return report(batch, e.message) if attempt > @options[:retries]

        sleep(BACKOFF * (2**(attempt - 1)))

        retry
      end

      refused(batch, failures, retried: attempt.positive?)
    end

    # After a retry, a jid that the server already has is a job of the first
    # send that went in before the connection broke, so it is not an error.
    def refused(batch, failures, retried:)
      failures.each do |jid, reason|
        next if retried && reason.to_s.include?(DUPLICATE)

        report(batch.select { |job| job.jid == jid }, reason)
      end
    end

    def sent(count)
      @lock.synchronize do
        @pending = [@pending - count, 0].max

        @drained.broadcast if @pending.zero?
      end
    end

    def report(jobs, reason)
      return if jobs.empty?

      return @on_error.call(jobs, reason) if @on_error

      jobs.each do |job|
        log(:error, "[anway] async push failed: #{reason} job=#{JSON.generate(job.to_h)}")
      end
    rescue StandardError => e
      log(:error, "[anway] async push on_error failed: #{e.class}: #{e.message}")
    end

    def log(level, message)
      (@logger || Anway.config.logger)&.public_send(level, message)
    end

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
