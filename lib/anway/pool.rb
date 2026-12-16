# frozen_string_literal: true

module Anway
  # Connections open at first use. A forked process starts with an empty pool
  # and does not touch the sockets of its parent.
  #
  # A connection that was not used for idle_timeout seconds is closed and a new
  # one opens before use, because a proxy or a NAT on the path can drop an idle
  # socket with no notice. nil keeps idle connections.
  class Pool
    DEFAULT_IDLE_TIMEOUT = 30

    # A wrapper, because a pop timeout also returns nil. used_at is the
    # monotonic time of the last use.
    Slot = Data.define(:connection, :used_at)

    def initialize(size, idle_timeout: DEFAULT_IDLE_TIMEOUT, &opener)
      @size = size
      @idle_timeout = idle_timeout
      @opener = opener
      @lock = Mutex.new
      @closed = false

      reset
    end

    # Yields the connection, and true when it was in the pool before (a
    # reused socket), false when it opened now.
    def with(timeout:)
      connection = checkout(timeout)
      reused = !connection.nil?
      healthy = false

      begin
        connection ||= @opener.call

        result = yield connection, reused
        healthy = true

        result
      rescue ServerError, NotUnique
        healthy = true

        raise
      ensure
        checkin(connection, healthy)
      end
    end

    # Adds free slots up to size. A pool does not shrink: a free connection
    # stays open until close.
    def grow(size)
      @lock.synchronize do
        return if @closed || size <= @size

        @slots.max = size
        (size - @size).times { @slots.push(empty_slot) }
        @size = size
      end
    end

    def close
      @lock.synchronize do
        return if @closed

        @closed = true
      end

      @slots.close

      @size.times do
        @slots.pop(timeout: 1)&.connection&.close
      end
    end

    private

    def reset
      @pid = Process.pid
      @slots = Thread::SizedQueue.new(@size)

      @size.times { @slots.push(empty_slot) }
    end

    def empty_slot
      Slot.new(connection: nil, used_at: nil)
    end

    def checkout(timeout)
      raise Closed if @closed

      @lock.synchronize { reset unless @pid == Process.pid }

      entry = @slots.pop(timeout: timeout)

      raise Closed if entry.nil? && @slots.closed?
      raise PoolTimeout if entry.nil?

      fresh(entry)
    end

    # Returns the connection of the slot, or nil when it was idle too long.
    def fresh(entry)
      connection = entry.connection

      return connection unless connection && idle?(entry)

      connection.close

      nil
    end

    def idle?(entry)
      @idle_timeout && monotonic - entry.used_at > @idle_timeout
    end

    def checkin(connection, healthy)
      connection&.close unless healthy

      return connection&.close if @slots.closed?

      @slots.push(healthy && connection ? Slot.new(connection: connection, used_at: monotonic) : empty_slot)
    rescue ClosedQueueError
      connection&.close
    end

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
