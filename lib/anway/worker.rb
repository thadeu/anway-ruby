# frozen_string_literal: true

module Anway
  # Makes a class a job:
  #
  #   class WelcomeJob
  #     include Anway::Worker
  #
  #     anway_options event: 'email.welcome', retry: 5
  #     anway_options topics: %w[user.created], queue: 'mailers'
  #     anway_options cron: '0 9 * * *'
  #
  #     def perform(user_id); end
  #   end
  #
  #   WelcomeJob.perform_async(42)
  #   WelcomeJob.set(queue: 'low', unique_for: 60).perform_async(42)
  #   WelcomeJob.perform_bulk([[1], [2], [3]])
  #   WelcomeJob.push_async(42)
  #
  # The keys are the input contract (Anway::Options). The event is the job
  # type on the wire, and the default is the class name. Each topic makes one
  # subscription, and each cron schedule one cron entry. The worker sends both
  # when it starts.
  module Worker
    DEFAULT_BACKTRACE = 30

    # One topic, queue, and event. retry and reserve_for are the options of
    # each copy.
    Subscription = Data.define(:topic, :queue, :event, :retry, :reserve_for)

    # A subclass does not inherit these keys.
    OWN_KEYS = %i[event topics cron].freeze

    @registry = {}
    @lock = Mutex.new

    class << self
      def included(base)
        base.extend(ClassMethods)
        base.extend(DSL::ClassMethods)

        register(base) if base.name
      end

      # Each event has one class. A class with the same name replaces the old
      # one, as after a code reload. Another class with the same event raises
      # ArgumentError.
      def register(klass, old_event: nil)
        event = klass.anway_options[:event]

        @lock.synchronize do
          current = @registry[event]

          if current && !current.equal?(klass) && current.name != klass.name
            raise ArgumentError, "event #{event.inspect} already has the class #{current.name}, so #{klass.name} cannot use it"
          end

          @registry.delete(old_event) if old_event && @registry[old_event].equal?(klass)
          @registry[event] = klass
        end
      end

      def classes
        @lock.synchronize { @registry.values }
      end

      # The subscriptions of all registered classes. A worker sends them with
      # SUBSCRIBE when it starts.
      def subscriptions
        classes.flat_map(&:subscriptions).uniq
      end

      # The cron entries of all registered classes, in the format of
      # Anway::Cron. A worker sends them with SCHEDULE when it starts.
      def cron_entries
        classes.flat_map(&:cron_entries).uniq
      end

      # Only registered classes run. The event comes from the network, so it
      # never becomes a constant lookup. The lookup by the class name below
      # uses a registered name, and returns the newest class after a reload.
      def find(event)
        klass = @lock.synchronize { @registry[event] }

        raise UnknownJob, "no handler for event #{event.inspect}" unless klass

        klass.name ? Object.const_get(klass.name) : klass
      end
    end

    attr_accessor :job

    def jid
      job&.jid
    end

    # Updates the progress of a tracked job.
    def track(percent: nil, desc: nil, reserve_until: nil)
      Anway.client.track_set(jid, percent: percent, desc: desc, reserve_until: reserve_until)
    end

    module ClassMethods
      def inherited(subclass)
        super

        Worker.register(subclass) if subclass.name
      end

      # With keys, adds one option set to the class. The keys are
      # Anway::Options::DECLARATION, and an unknown key raises ArgumentError.
      #
      # Without keys, returns the options of the class: the options of the
      # parent class without event, topics, and cron, then each set in call
      # order. event, topics, and cron are always in the result.
      #
      # The sets of Anway::Worker::DSL always win over the sets of
      # anway_options, in any call order.
      def anway_options(**options)
        return declared_options if options.empty?

        add_option_set(options, dsl: false)
      end

      # Adds one option set. dsl: true puts it in the sets of
      # Anway::Worker::DSL, which merge after the anway_options sets.
      def add_option_set(options, dsl:)
        Options.check!(options, Options::DECLARATION)

        # Translates the set now, so that a bad value, such as an on_dead
        # without an event, fails when the class loads.
        Options.wire(options.except(*OWN_KEYS))

        options = options.merge(event: event_name(options[:event])) if options.key?(:event)
        old_event = declared_options[:event]

        sets = dsl ? (@anway_dsl_sets ||= []) : (@anway_option_sets ||= [])
        sets << options.freeze

        register_event(old_event, sets) if options.key?(:event)

        declared_options
      end

      # One subscription for each topic, with the event, queue, retry, and
      # reserve_for of the class. Without a queue, the copies go to default.
      def subscriptions
        options = declared_options
        queue = (options[:queue] || 'default').to_s

        options[:topics].map do |topic|
          Subscription.new(
            topic: topic,
            queue: queue,
            event: options[:event],
            retry: options[:retry],
            reserve_for: options[:reserve_for]
          )
        end
      end

      # One cron entry for each cron schedule. Its job has the event, queue,
      # retry, and reserve_for of the class. Without a queue, the job goes to
      # default.
      def cron_entries
        options = declared_options

        job = {
          'type' => options[:event],
          'queue' => (options[:queue] || 'default').to_s,
          'retry' => options[:retry],
          'reserve_for' => options[:reserve_for]
        }.compact

        options[:cron].map { |schedule| { 'schedule' => schedule, 'job' => job } }
      end

      def perform_async(*args)
        enqueue_with(args, {})
      end

      def perform_at(time, *args)
        enqueue_with(args, { at: time })
      end

      # As perform_async, but the caller does not wait for the server: the job
      # goes to the pusher of the client (Anway.push_async).
      def push_async(*args)
        enqueue_with(args, {}, async: true)
      end

      def perform_in(seconds, *args)
        enqueue_with(args, { at: Time.now + seconds.to_f })
      end

      # Changes the options for one push, with the push keys of
      # Anway::Options::PUSH: WelcomeJob.set(queue: 'low').perform_async(1)
      def set(**options)
        Options.check!(options, Options::PUSH)

        Setter.new(self, options)
      end

      # Pushes one job for each item, and each item is the args of one job:
      # WelcomeJob.perform_bulk([[1], [2], [3]]). All jobs are built before
      # the first send, so a bad item sends no job. Each Client::MAX_BULK jobs
      # go in one PUSHB. Returns the reason for each refused job by jid, or {}
      # when all jobs are in. Inside a database transaction, the push waits
      # for the commit and returns nil.
      def perform_bulk(args_list)
        bulk_with(args_list, {})
      end

      def enqueue_with(args, options, async: false)
        event, push = push_options(options)
        job = Job.new(event, args, **push)

        async ? Anway.enqueue_async(job) : Anway.enqueue(job)
      end

      def bulk_with(args_list, options)
        raise ArgumentError, "perform_bulk needs an array of args: #{args_list.inspect}" unless args_list.is_a?(Array)

        event, push = push_options(options)

        jobs = args_list.map do |args|
          Job.validate_args!(args)

          Job.new(event, args, **push)
        end

        Anway.push_bulk(jobs)
      end

      private :add_option_set

      private

      # The event, and the push keys: the options of the class, then the
      # options of the push, merge with the same rules as two anway_options
      # calls.
      def push_options(options)
        declared = declared_options
        push = Options.merge({ backtrace: DEFAULT_BACKTRACE }, declared.except(*OWN_KEYS), options)

        [declared[:event], push]
      end

      def declared_options
        parent = superclass.respond_to?(:anway_options) ? superclass.anway_options.except(*OWN_KEYS) : {}

        Options.merge({ event: name, topics: [], cron: [] }, parent, *@anway_option_sets, *@anway_dsl_sets).freeze
      end

      # A set with an event that another class has does not stay.
      def register_event(old_event, sets)
        return unless name

        Worker.register(self, old_event: old_event)
      rescue ArgumentError
        sets.pop

        raise
      end

      def event_name(value)
        event = value.to_s

        raise ArgumentError, 'event must not be empty' if event.empty?

        event
      end
    end

    class Setter
      def initialize(klass, options)
        @klass = klass
        @options = options
      end

      def perform_async(*args)
        @klass.enqueue_with(args, @options)
      end

      def push_async(*args)
        @klass.enqueue_with(args, @options, async: true)
      end

      def perform_at(time, *args)
        @klass.enqueue_with(args, @options.merge(at: time))
      end

      def perform_in(seconds, *args)
        @klass.enqueue_with(args, @options.merge(at: Time.now + seconds.to_f))
      end

      def perform_bulk(args_list)
        @klass.bulk_with(args_list, @options)
      end
    end
  end
end
