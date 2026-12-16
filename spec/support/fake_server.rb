# frozen_string_literal: true

require 'socket'

# A small server that speaks the handshake and answers each command with a
# block, so a spec can drop a connection at a chosen command. The block gets
# the command line and the count of commands so far, and returns a reply line
# such as "+OK", or :close to close the socket with no reply.
class FakeServer
  attr_reader :connections, :commands

  def initialize(&responder)
    @responder = responder
    @server = TCPServer.new('127.0.0.1', 0)
    @connections = 0
    @commands = []
    @lock = Mutex.new
    @thread = Thread.new { accept_loop }
  end

  def url
    "tcp://127.0.0.1:#{@server.addr[1]}"
  end

  def close
    @server.close
    @thread.kill
  end

  private

  def accept_loop
    loop do
      socket = @server.accept

      @lock.synchronize { @connections += 1 }

      Thread.new { serve(socket) }
    end
  rescue IOError, SystemCallError
    nil
  end

  def serve(socket)
    socket.write("+HI {\"v\":2}\r\n")
    socket.gets
    socket.write("+OK\r\n")

    while (line = socket.gets)
      count = @lock.synchronize { (@commands << line.chomp).size }
      reply = @responder.call(line.chomp, count)

      break if reply == :close

      socket.write("#{reply}\r\n")
    end
  rescue IOError, SystemCallError
    nil
  ensure
    socket.close
  end
end
