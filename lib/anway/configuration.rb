# frozen_string_literal: true

require 'logger'
require_relative 'pusher'

module Anway
  class Configuration
    attr_accessor :url, :console_url, :pool_size, :timeout, :tls, :logger, :push_wrapper, :reloader, :log_tags,
                  :idle_timeout, :reconnect_attempts, :reconnect_max_delay
    attr_reader :middleware, :error_handlers, :async_push, :push_error_handler

    def initialize
      @url = nil
      @console_url = nil
      @pool_size = 8
      @timeout = 10
      @tls = nil
      @idle_timeout = Pool::DEFAULT_IDLE_TIMEOUT
      @reconnect_attempts = Client::RECONNECT_ATTEMPTS
      @reconnect_max_delay = Client::RECONNECT_MAX_DELAY
      @log_tags = true
      @logger = Logger.new($stdout, level: Logger::INFO)
      @push_wrapper = ->(&block) { block.call }
      @reloader = ->(&block) { block.call }
      @middleware = []
      @error_handlers = []
      @async_push = Pusher::DEFAULTS.dup
      @push_error_handler = nil
    end

    # The options of Anway::Client that keep its connections up.
    def connection_options
      { idle_timeout: idle_timeout, reconnect_attempts: reconnect_attempts, reconnect_max_delay: reconnect_max_delay }
    end

    # The options of push_async: batch, linger (seconds), max_pending,
    # retries, and close_timeout (seconds). See Anway::Pusher.
    def async_push=(options)
      Options.check!(options, Pusher::DEFAULTS.keys)

      @async_push = Pusher::DEFAULTS.merge(options)
    end

    # Called with the jobs and the reason when an async push fails for good.
    # The default writes each job JSON to the logger.
    def on_push_error(&block)
      @push_error_handler = block
    end

    # The first middleware added is the outermost. An object has `call(job)`
    # and yields to run the next one.
    def use(middleware)
      @middleware << middleware
    end

    def on_error(&block)
      @error_handlers << block
    end
  end
end
