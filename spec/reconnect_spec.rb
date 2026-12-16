# frozen_string_literal: true

require 'net/http'
require 'socket'

RSpec.describe 'reconnect' do
  let(:fakes) { [] }

  after { fakes.each(&:close) }

  # The tags of the client cron entries, as GET /api/v1/schedules shows them.
  def cron_tags(api_addr)
    host, port = api_addr.split(':')
    body = Net::HTTP.new(host, port.to_i).get('/api/v1/schedules', 'Authorization' => 'Bearer t').body

    JSON.parse(body)['cron'].select { |entry| entry['source'] == 'client' }.map { |entry| entry['tag'] }
  end

  def fake(&responder)
    FakeServer.new(&responder).tap { |server| fakes << server }
  end

  it 'R01 sends a push again on a new connection when the old one was closed' do
    server = fake { |_line, count| count == 1 ? :close : '+OK' }
    client = open_client(server.url)

    expect(client.push(Anway::Job.new('x'))).to be_a(String)
    expect(server.connections).to eq(2)
    expect(server.commands.size).to eq(2)
  end

  it 'R02 treats a known jid after a resend as pushed' do
    server = fake { |_line, count| count == 1 ? :close : '-ERR job id already exists' }
    client = open_client(server.url)
    job = Anway::Job.new('x')

    expect(client.push(job)).to eq(job.jid)
  end

  it 'R02 drops known jids from the failures of a resent bulk push' do
    jobs = [Anway::Job.new('x'), Anway::Job.new('y')]

    server = fake do |_line, count|
      next :close if count == 1

      "+#{JSON.generate(jobs[0].jid => 'job id already exists', jobs[1].jid => 'bad job')}"
    end

    client = open_client(server.url)

    expect(client.push_bulk(jobs)).to eq(jobs[1].jid => 'bad job')
  end

  it 'R03 does not resend after a reply of the server' do
    server = fake { '-ERR nope' }
    client = open_client(server.url)

    expect { client.push(Anway::Job.new('x')) }.to raise_error(Anway::ServerError)
    expect(server.commands.size).to eq(1)
  end

  it 'R03 raises NotUnique with no resend' do
    server = fake { '-NOTUNIQUE job not unique' }
    client = open_client(server.url)

    expect { client.push(Anway::Job.new('x')) }.to raise_error(Anway::NotUnique)
    expect(server.commands.size).to eq(1)
  end

  it 'R04 stops the resends after reconnect_timeout' do
    server = fake { :close }
    client = open_client(server.url, reconnect_timeout: 0.3)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    expect { client.push(Anway::Job.new('x')) }.to raise_error(Anway::ConnectionError)

    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    expect(elapsed).to be < 1
    expect(server.commands.size).to be > 1
  end

  it 'R04 sends no resend with a negative or nil reconnect_timeout' do
    [-1, nil].each do |limit|
      server = fake { :close }
      client = open_client(server.url, reconnect_timeout: limit)

      expect { client.push(Anway::Job.new('x')) }.to raise_error(Anway::ConnectionError)
      expect(server.commands.size).to eq(1)
    end
  end

  it 'R04 resends at once when a pooled socket was dead, and counts the reconnect' do
    server = fake { |_line, count| count == 2 ? :close : '+OK' }
    client = open_client(server.url, pool_size: 1)

    client.push(Anway::Job.new('x'))

    expect(client.reconnects).to eq(0)

    client.push(Anway::Job.new('x'))

    expect(server.commands.size).to eq(3)
    expect(client.reconnects).to eq(1)
  end

  it 'R05 opens a new connection for one that was idle too long' do
    server = fake { '+OK' }
    client = open_client(server.url, pool_size: 1, idle_timeout: 0.05)

    client.push(Anway::Job.new('x'))
    sleep 0.1
    client.push(Anway::Job.new('x'))

    expect(server.connections).to eq(2)
  end

  it 'R05 keeps a connection that was used within idle_timeout' do
    server = fake { '+OK' }
    client = open_client(server.url, pool_size: 1, idle_timeout: 30)

    2.times { client.push(Anway::Job.new('x')) }

    expect(server.connections).to eq(1)
  end

  it 'R06 turns on TCP keepalive' do
    server = fake { '+OK' }
    endpoint = Anway::Client::Endpoint.new(host: '127.0.0.1', port: URI(server.url).port, password: nil, tls: false)
    connection = Anway::Connection.new(endpoint, timeout: 2)
    socket = connection.instance_variable_get(:@io)

    expect(socket.getsockopt(Socket::SOL_SOCKET, Socket::SO_KEEPALIVE).bool).to be(true)
  ensure
    connection&.close
  end

  context 'with a real server' do
    let(:server) { start_server }

    it 'R07 pushes at once after a server restart, with no error' do
      client = open_client(server.url)

      client.push(Anway::Job.new('x'))
      server.restart

      expect { client.push(Anway::Job.new('x')) }.not_to raise_error
      expect(client.queue_sizes['default']).to eq(2)
    end

    it 'R08 keeps a worker running after a server restart' do
      done = Queue.new
      runner = Anway::Runner.new(concurrency: 2, url: server.url, subscriptions: [], cron: [])

      stub_const('ReconnectJob', Class.new do
        include Anway::Worker

        anway_options event: 'reconnect.job'

        define_method(:perform) { |value| done << value }
      end)

      Anway::Worker.register(ReconnectJob)
      run_in_thread(runner)

      client = open_client(server.url)

      client.push(Anway::Job.new('reconnect.job', [1]))

      expect(done.pop(timeout: 5)).to eq(1)

      server.restart
      client.push(Anway::Job.new('reconnect.job', [2]))

      expect(done.pop(timeout: 10)).to eq(2)
    ensure
      runner&.stop
    end

    it 'R10 sends the subscriptions and the cron entries again after a server lost its data' do
      api_addr = "127.0.0.1:#{TCPServer.new('127.0.0.1', 0).then { |socket| socket.addr[1].tap { socket.close } }}"
      server = start_server('ANWAY_API_ADDR' => api_addr, 'ANWAY_API_TOKEN' => 't')

      subscription = Anway::Worker::Subscription.new(
        topic: 'user.created', queue: 'default', event: 'welcome', retry: nil, reserve_for: nil
      )

      runner = Anway::Runner.new(
        concurrency: 1,
        url: server.url,
        tag: 'shop',
        beat_interval: 0.2,
        subscriptions: [subscription],
        cron: [{ 'schedule' => '0 0 * * *', 'job' => { 'type' => 'refill' } }],
        logger: Logger.new(File::NULL)
      )

      run_in_thread(runner)

      client = open_client(server.url)

      wait_for { client.publish('user.created').jobs == 1 }

      server.restart_fresh

      wait_for(10) { client.publish('user.created').jobs == 1 }
      wait_for(10) { cron_tags(api_addr).include?('shop') }
    ensure
      runner&.stop
    end

    it 'R09 starts a worker that waits for the server to come up' do
      done = Queue.new

      stub_const('LateJob', Class.new do
        include Anway::Worker

        anway_options event: 'late.job'

        define_method(:perform) { |value| done << value }
      end)

      Anway::Worker.register(LateJob)
      server.kill

      runner = Anway::Runner.new(concurrency: 1, url: server.url, subscriptions: [], cron: [])
      thread = run_in_thread(runner)

      sleep 0.3
      server.start
      open_client(server.url).push(Anway::Job.new('late.job', [1]))

      expect(done.pop(timeout: 10)).to eq(1)

      runner.stop

      expect(thread.join(10)).to be_truthy
    end
  end
end
