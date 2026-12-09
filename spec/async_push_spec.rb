# frozen_string_literal: true

# A client stand-in for the pusher: it keeps each PUSHB and PUSH, and can hold
# the answers or fail.
class ScriptedClient
  attr_reader :bulks, :pushes
  attr_accessor :failures, :errors

  def initialize
    @bulks = []
    @pushes = []
    @failures = {}
    @errors = []
    @gate = Queue.new
    @held = false
  end

  def hold!
    @held = true
  end

  def release!
    @held = false
    10.times { @gate << true }
  end

  def push_bulk(jobs)
    @gate.pop if @held

    error = @errors.shift

    raise error if error

    @bulks << jobs.map(&:jid)

    @failures
  end

  def push(job)
    @gate.pop if @held

    @pushes << job.jid

    job.jid
  end
end

class AsyncNoopJob
  include Anway::Worker

  def perform; end
end

RSpec.describe 'async push' do
  let(:server) { start_server }
  let(:client) { Anway::Client.new(server.url, async: { linger: 0.02 }) }

  after { client.close }

  it 'A01 returns the jid before the server has the job, and the job arrives after linger' do
    job = Anway::Job.new('x', [1])

    expect(client.push_async(job)).to eq(job.jid)
    expect(client.queue_sizes['default']).to be_nil
    expect(client.flush(2)).to be(true)
    expect(client.queue_sizes['default']).to eq(1)
  end

  it 'A02 sends 250 jobs in 3 PUSHB, in the order of the calls' do
    scripted = ScriptedClient.new
    pusher = Anway::Pusher.new(scripted, batch: 100, linger: 0.5)
    jobs = Array.new(250) { |n| Anway::Job.new('x', [n]) }

    jobs.each { |job| pusher.push(job) }

    expect(pusher.flush(5)).to be(true)
    expect(scripted.bulks.map(&:size)).to eq([100, 100, 50])
    expect(scripted.bulks.flatten).to eq(jobs.map(&:jid))
  end

  it 'A02 puts 250 jobs on a real server' do
    250.times { |n| client.push_async(Anway::Job.new('x', [n])) }

    expect(client.flush(5)).to be(true)
    expect(client.queue_sizes['default']).to eq(250)
  end

  it 'A03 waits for its own PUSH when max_pending jobs wait, and drops no job' do
    scripted = ScriptedClient.new
    pusher = Anway::Pusher.new(scripted, max_pending: 2, linger: 0)

    scripted.hold!

    2.times { |n| pusher.push(Anway::Job.new('x', [n])) }

    third = Anway::Job.new('x', [2])
    returned = Thread.new { pusher.push(third) }

    sleep 0.1

    expect(returned).to be_alive
    expect(scripted.pushes).to be_empty

    scripted.release!

    expect(returned.value).to eq(third.jid)
    expect(scripted.pushes).to eq([third.jid])
    expect(pusher.flush(2)).to be(true)
    expect(scripted.bulks.flatten.size).to eq(2)
  end

  it 'A04 sends a failed PUSHB again, and the jobs arrive once' do
    scripted = ScriptedClient.new
    scripted.errors = [Anway::ConnectionError.new('reset')]
    pusher = Anway::Pusher.new(scripted, linger: 0)
    job = Anway::Job.new('x', [1])

    pusher.push(job)

    expect(pusher.flush(2)).to be(true)
    expect(scripted.bulks).to eq([[job.jid]])
  end

  it 'A04 gives the jobs to on_error when the retries end' do
    scripted = ScriptedClient.new
    scripted.errors = Array.new(3) { Anway::ConnectionError.new('down') }
    reported = []
    pusher = Anway::Pusher.new(scripted, linger: 0, retries: 2, on_error: ->(jobs, reason) { reported << [jobs.map(&:jid), reason] })
    job = Anway::Job.new('x', [1])

    pusher.push(job)

    expect(pusher.flush(3)).to be(true)
    expect(scripted.bulks).to be_empty
    expect(reported).to eq([[[job.jid], 'down']])
  end

  it 'A04 writes the job JSON to the logger when there is no on_error' do
    scripted = ScriptedClient.new
    scripted.errors = [Anway::ConnectionError.new('down')]
    output = StringIO.new
    pusher = Anway::Pusher.new(scripted, linger: 0, retries: 0, logger: Logger.new(output))

    pusher.push(Anway::Job.new('x', [{ 'id' => 7 }]))
    pusher.flush(2)

    expect(output.string).to include('async push failed: down').and include('"args":[{"id":7}]')
  end

  it 'A05 gives a refused job to on_error, and the others go in' do
    existing = client.push(Anway::Job.new('x', [0]))
    reported = []
    refusing = Anway::Client.new(server.url, async: { linger: 0.02, on_error: ->(jobs, reason) { reported << [jobs.map(&:jid), reason] } })

    refusing.push_async(Anway::Job.new('x', [1]))
    refusing.push_async(Anway::Job.new('x', [2], jid: existing))
    refusing.push_async(Anway::Job.new('x', [3]))

    expect(refusing.flush(2)).to be(true)
    expect(reported.map(&:first)).to eq([[existing]])
    expect(reported.first.last).to be_a(String).and(satisfy { |reason| !reason.empty? })
    expect(client.queue_sizes['default']).to eq(3)
  ensure
    refusing&.close
  end

  it 'A06 sends the waiting jobs at close, and a push after close raises Closed' do
    pusher_client = Anway::Client.new(server.url, async: { linger: 10 })

    5.times { |n| pusher_client.push_async(Anway::Job.new('x', [n])) }
    pusher_client.close

    expect(client.queue_sizes['default']).to eq(5)
    expect { pusher_client.push_async(Anway::Job.new('x')) }.to raise_error(Anway::Closed)
  end

  it 'raises in the caller for a job that is not valid' do
    expect { client.push_async(Anway::Job.new('x', [Object.new])) }.to raise_error(ArgumentError)
  end

  it 'refuses a batch larger than PUSHB takes' do
    expect { Anway::Pusher.new(ScriptedClient.new, batch: 1001) }.to raise_error(ArgumentError, /batch/)
  end

  it 'a forked process does not send the jobs of its parent' do
    scripted = ScriptedClient.new
    pusher = Anway::Pusher.new(scripted, linger: 10)

    pusher.push(Anway::Job.new('x', [1]))

    reader, writer = IO.pipe

    pid = fork do
      reader.close
      writer.write(pusher.pending.to_s)
      writer.close
      exit!(0)
    end

    writer.close
    Process.wait(pid)

    expect(reader.read).to eq('0')
    expect(pusher.pending).to eq(1)
  end

  describe 'Anway.push_async' do
    before { Anway.config.url = server.url }

    it 'pushes through the pusher of the default client' do
      jid = Anway.push_async('x', [1], queue: 'events')

      expect(jid).to be_a(String)
      expect(Anway.flush(2)).to be(true)
      expect(Anway.client.queue_sizes['events']).to eq(1)
    end

    it 'a worker class pushes with push_async' do
      AsyncNoopJob.set(queue: 'later').push_async

      expect(Anway.flush(2)).to be(true)
      expect(Anway.client.queue_sizes['later']).to eq(1)
    end

    it 'a test mode treats it as enqueue' do
      Anway::Testing.fake!

      Anway.push_async('x', [1])

      expect(Anway::Testing.jobs.map(&:type)).to eq(['x'])
    end
  end
end
