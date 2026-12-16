# frozen_string_literal: true

require_relative 'anway/version'
require_relative 'anway/errors'
require_relative 'anway/configuration'
require_relative 'anway/options'
require_relative 'anway/cron'
require_relative 'anway/job'
require_relative 'anway/connection'
require_relative 'anway/pool'
require_relative 'anway/client'
require_relative 'anway/pusher'
require_relative 'anway/worker'
require_relative 'anway/worker/dsl'
require_relative 'anway/executor'
require_relative 'anway/queues'
require_relative 'anway/runner'
require_relative 'anway/settings'
require_relative 'anway/daemon'
require_relative 'anway/server'
require_relative 'anway/console'
require_relative 'anway/web'
require_relative 'anway/api'
require_relative 'anway/job_info'
require_relative 'anway/inspect'
require_relative 'anway/inspect_command'
require_relative 'anway/puma/plugin'
require_relative 'anway/railtie' if defined?(Rails::Railtie)

module Anway
  @lock = Mutex.new

  class << self
    def config
      @config ||= Configuration.new
    end

    def configure
      yield config
    end

    def client
      @lock.synchronize do
        @client ||= Client.new(
          config.url, pool_size: config.pool_size, timeout: config.timeout, tls: config.tls, async: async_options,
          **config.connection_options
        )
      end
    end

    # Sends a job with no local class, for a worker in any language. The
    # options are the push keys of the input contract.
    def push(event, args = [], **options)
      enqueue(Job.new(event, args, **options))
    end

    # Inside a database transaction, the push waits for the commit.
    def enqueue(job)
      testing = const_defined?(:Testing) ? Testing : nil

      return testing.enqueue(job) if testing&.mode

      config.push_wrapper.call { client.push(job) }

      job.jid
    end

    # As push, but the job goes to the pusher of the client, which sends it
    # with PUSHB in the background, so the caller does not wait for the
    # server. Returns the jid. Use it for jobs that the app can lose in a
    # crash, such as events and notifications. See Anway::Pusher.
    def push_async(event, args = [], **options)
      enqueue_async(Job.new(event, args, **options))
    end

    # Inside a database transaction, the job goes to the pusher after the
    # commit. A test mode treats it as enqueue.
    def enqueue_async(job)
      testing = const_defined?(:Testing) ? Testing : nil

      return testing.enqueue(job) if testing&.mode

      flush_at_exit

      config.push_wrapper.call { client.push_async(job) }

      job.jid
    end

    # Waits until the server has the jobs of push_async. Returns false when
    # the timeout ends first.
    def flush(timeout = nil)
      @client ? @client.flush(timeout) : true
    end

    # Sends the jobs with one PUSHB for each Client::MAX_BULK jobs. Returns
    # the reason for each refused job by jid, from all the sends, or {} when
    # all jobs are in. Inside a database transaction, the push waits for the
    # commit and returns nil.
    def push_bulk(jobs)
      jobs = jobs.to_a
      testing = const_defined?(:Testing) ? Testing : nil

      return testing.push_bulk(jobs) if testing&.mode

      failures = nil

      config.push_wrapper.call do
        failures = jobs.each_slice(Client::MAX_BULK).reduce({}) { |merged, slice| merged.merge(client.push_bulk(slice)) }
      end

      failures
    end

    # Sends one event to each subscription of the topic. Returns a
    # Client::Published. Inside a database transaction, the publish waits for
    # the commit and returns nil.
    def publish(topic, args = [], **options)
      Job.validate_args!(args)

      testing = const_defined?(:Testing) ? Testing : nil

      return testing.publish(topic, args, **options) if testing&.mode

      published = nil

      config.push_wrapper.call { published = client.publish(topic, args, **options) }

      published
    end

    # Sends the events with one PUBLISHB for each Client::MAX_BULK events.
    # Each event is a hash with topic: and args:, and the options of publish.
    # Returns one Client::PublishResult for each event, in the same order.
    # Inside a database transaction, the publish waits for the commit and
    # returns nil.
    def publish_bulk(events)
      events = events.to_a
      testing = const_defined?(:Testing) ? Testing : nil

      return testing.publish_bulk(events) if testing&.mode

      results = nil

      config.push_wrapper.call do
        results = events.each_slice(Client::MAX_BULK).flat_map { |slice| client.publish_bulk(slice) }
      end

      results
    end

    # Replaces all cron entries of the tag on the server. In a test mode,
    # Anway::Testing keeps them in Testing.schedules.
    #
    #   Anway.schedule('shop', [{ schedule: '0 0 * * *', job: { type: 'credits.refill' } }])
    def schedule(tag, entries)
      testing = const_defined?(:Testing) ? Testing : nil

      return testing.schedule(tag, entries) if testing&.mode

      client.schedule(tag, entries)
    end

    # Removes all cron entries of the tag. A missing tag is not an error.
    def unschedule(tag)
      testing = const_defined?(:Testing) ? Testing : nil

      return testing.unschedule(tag) if testing&.mode

      client.unschedule(tag)
    end

    # The cron entries that the worker sends with SCHEDULE when it starts:
    # those of the job classes (anway_options cron:), then those of the cron
    # key of config/anway.yml, with no duplicates. An app spec can check its
    # declarations with it.
    def cron(settings = Settings.load)
      (Worker.cron_entries + settings.cron).uniq
    end

    # The jobs on the server. With no set, a summary of each set. With a set
    # (:waiting, :working, :retries, :scheduled, :dead or "queue:name"), an
    # Enumerable of JobInfo that reads pages only as far as it is read.
    #
    #   Anway.jobs
    #   Anway.jobs(set: :retries, type: "EmitInvoiceJob").first(5)
    def jobs(set: nil, type: nil, queue: nil)
      if fake_testing?
        infos = Inspect.fake(Testing.jobs)

        return set ? infos.select { |info| set.to_s == 'waiting' && (type.nil? || info.name.include?(type.to_s)) && (queue.nil? || info.queue == queue) } : Inspect::Summary.new(sets: [{ set: 'waiting', count: infos.size }])
      end

      return Inspect.summary(api) unless set

      Inspect::Jobs.new(api, set: set, type: type, queue: queue)
    end

    # One job by its jid, as JobInfo, or nil when it finished or never
    # existed. Active Job sets provider_job_id to the jid:
    #
    #   Anway.job(MyJob.perform_later(id).provider_job_id)
    def job(jid)
      return Inspect.fake(Testing.jobs).find { |info| info.jid == jid } if fake_testing?

      reply = api.job(jid)

      reply && JobInfo.from_api(reply['job'], set: reply['set'])
    end

    # The HTTP API client for Anway.jobs and Anway.job.
    def api
      @api ||= Api.from_settings
    end

    attr_writer :api

    def reset!
      @lock.synchronize do
        @client&.close
        @client = nil
      end

      @api = nil
    end

    private

    def async_options
      config.async_push.merge(on_error: config.push_error_handler, logger: config.logger)
    end

    # A normal exit sends the jobs that wait in the pusher.
    def flush_at_exit
      return if @flush_at_exit

      @lock.synchronize do
        next if @flush_at_exit

        @flush_at_exit = true

        at_exit { @client&.pusher&.close }
      end
    end

    def fake_testing? = const_defined?(:Testing) && Testing.mode == :fake
  end
end
