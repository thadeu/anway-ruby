# frozen_string_literal: true

require 'fileutils'
require 'tmpdir'

RSpec.describe Anway::Settings do
  def settings(content = {}, environment: 'development', env: {})
    described_class.new(content, environment: environment, env: env)
  end

  it 'runs an embedded server on the local address by default' do
    subject = settings

    expect(subject.mode).to eq('embedded')
    expect(subject.client_url).to eq('tcp://127.0.0.1:7419')
    expect(subject.server_env).to include('ANWAY_ADDR' => '127.0.0.1:7419', 'ANWAY_DATA_DIR' => File.expand_path('storage/anway'), 'ANWAY_API_ADDR' => '127.0.0.1:7420')
  end

  it 'uses an external server when the file has a url' do
    subject = settings({ 'production' => { 'url' => 'tcp://:p@anway.internal:7419' } }, environment: 'production')

    expect(subject.mode).to eq('external')
    expect(subject.client_url).to eq('tcp://:p@anway.internal:7419')
  end

  it 'uses an external server when ANWAY_URL is set' do
    subject = settings(env: { 'ANWAY_URL' => 'tcp://other:7419' })

    expect(subject).not_to be_embedded
    expect(subject.client_url).to eq('tcp://other:7419')
  end

  it 'lets server mode and ANWAY_SERVER choose against the url' do
    content = { 'server' => { 'mode' => 'embedded' } }

    expect(settings(content, env: { 'ANWAY_URL' => 'tcp://other:7419' })).to be_embedded
    expect(settings({}, env: { 'ANWAY_URL' => 'tcp://other:7419', 'ANWAY_SERVER' => 'embedded' })).to be_embedded
  end

  it 'merges the top keys and the server hash with the environment section' do
    content = {
      'concurrency' => 5,
      'queues' => %w[a b],
      'server' => { 'bind' => '0.0.0.0:7500' },
      'production' => { 'concurrency' => 20, 'server' => { 'password' => 'secret' } }
    }

    subject = settings(content, environment: 'production')

    expect(subject.worker_options).to eq(concurrency: 20, queues: %w[a b])
    expect(subject.client_url).to eq('tcp://:secret@127.0.0.1:7500')
    expect(subject.server_env).to include('ANWAY_ADDR' => '0.0.0.0:7500', 'ANWAY_PASSWORD' => 'secret')
  end

  it 'opens the HTTP API of an embedded server on the loopback, and of an external one only when web is set' do
    expect(settings.server_env).to include('ANWAY_API_ADDR' => '127.0.0.1:7420')
    expect(settings({ 'url' => 'tcp://x:7419' }).web).to be_nil

    subject = settings({ 'server' => { 'web' => '127.0.0.1:7420', 'web_token' => 'dev' } })

    expect(subject.server_env).to include('ANWAY_API_ADDR' => '127.0.0.1:7420', 'ANWAY_API_TOKEN' => 'dev')
  end

  it 'starts no console without a binary' do
    expect(settings).not_to be_console
  end

  it 'opens the server API for a console next to an embedded server, with one shared token' do
    subject = settings({ 'console' => { 'path' => 'bin/console' } })

    expect(subject.console_path).to eq(File.expand_path('bin/console'))
    expect(subject.console_url).to eq('http://127.0.0.1:7421')
    expect(subject.console_env).to include('ANWAY_UI_HOST' => '127.0.0.1', 'ANWAY_UI_PORT' => '7421', 'ANWAY_API_URL' => 'http://127.0.0.1:7420')
    expect(subject.server_env).to include('ANWAY_API_ADDR' => '127.0.0.1:7420')
    expect(subject.console_env['ANWAY_API_TOKEN']).to eq(subject.server_env['ANWAY_API_TOKEN']).and match(/\A\h{32}\z/)
  end

  it 'uses ANWAY_CONSOLE_PATH, and the API and token that the file names' do
    content = { 'url' => 'tcp://other:7419', 'console' => { 'api' => 'http://other:7420', 'token' => 't', 'bind' => '0.0.0.0:9000' } }
    subject = settings(content, env: { 'ANWAY_CONSOLE_PATH' => '/opt/anway-console' })

    expect(subject.console_path).to eq('/opt/anway-console')
    expect(subject.console_env).to eq('ANWAY_UI_HOST' => '0.0.0.0', 'ANWAY_UI_PORT' => '9000', 'HOST' => '0.0.0.0', 'PORT' => '9000', 'ANWAY_API_URL' => 'http://other:7420', 'ANWAY_API_TOKEN' => 't')
    expect(subject.console_url).to eq('http://127.0.0.1:9000')
  end

  it 'refuses a console that has no server API to read' do
    expect { settings({ 'url' => 'tcp://other:7419', 'console' => { 'path' => 'x' } }) }.to raise_error(ArgumentError, /server API/)
  end

  it 'ignores an environment section that has only comments, and keys it does not know' do
    subject = settings({ 'concurrency' => 3, 'production' => nil, 'staging' => { 'x' => 1 } }, environment: 'production')

    expect(subject.worker_options).to eq(concurrency: 3)
  end

  it 'refuses an external mode without a url, a bad mode, and a bad bind' do
    expect { settings({ 'server' => { 'mode' => 'external' } }) }.to raise_error(ArgumentError, /needs url/)
    expect { settings({ 'server' => { 'mode' => 'cloud' } }) }.to raise_error(ArgumentError, /embedded or external/)
    expect { settings({ 'server' => { 'bind' => 'localhost' } }) }.to raise_error(ArgumentError, /host:port/)
  end

  it 'loads the YAML file with ERB, and refuses a named file that does not exist' do
    path = File.expand_path('fixtures/anway.yml', __dir__)

    expect(described_class.load(path: path, environment: 'test', env: {}).worker_options).to include(concurrency: 3)
    expect { described_class.load(path: 'missing.yml', env: {}) }.to raise_error(ArgumentError, /not found/)
  end
  it 'reads the worker hostname, tag, and name from the file, with ANWAY_HOSTNAME, ANWAY_TAG, and ANWAY_WORKER_NAME first' do
    content = { 'hostname' => 'worker.1', 'tag' => 'shop', 'name' => 'Mailer' }
    env = { 'ANWAY_HOSTNAME' => 'web-7', 'ANWAY_TAG' => 'store', 'ANWAY_WORKER_NAME' => 'Billing' }

    expect(settings(content).worker_options).to include(hostname: 'worker.1', tag: 'shop', name: 'Mailer')
    expect(settings(content, env: env).worker_options).to include(hostname: 'web-7', tag: 'store', name: 'Billing')
    expect(settings.worker_options).not_to include(:hostname, :tag, :name)
  end

  it 'reads autoscale and refuses a bad one' do
    expect(settings({ 'autoscale' => { 'max' => 25 } }).worker_options[:autoscale]).to eq(max: 25)
    expect(settings({ 'autoscale' => { 'min' => 2, 'max' => 25 } }).worker_options[:autoscale]).to eq(min: 2, max: 25)
    expect(settings.worker_options).not_to include(:autoscale)
    expect { settings({ 'autoscale' => 25 }) }.to raise_error(ArgumentError, /autoscale/)
    expect { settings({ 'autoscale' => { 'min' => 30, 'max' => 25 } }) }.to raise_error(ArgumentError, /autoscale/)
  end

  it 'tells when the web token is random' do
    expect(settings({ 'server' => { 'web' => '127.0.0.1:7420' } })).to be_random_web_token
    expect(settings({ 'server' => { 'web' => '127.0.0.1:7420', 'web_token' => 'fixed' } })).not_to be_random_web_token
    expect(settings({ 'url' => 'tcp://x:7419' })).not_to be_random_web_token
  end
end

RSpec.describe Anway::Puma::Plugin do
  it 'runs only in development unless ANWAY_IN_PUMA says otherwise' do
    expect(described_class.enabled?({})).to be(true)
    expect(described_class.enabled?('RAILS_ENV' => 'production')).to be(false)
    expect(described_class.enabled?('RAILS_ENV' => 'production', 'ANWAY_IN_PUMA' => 'true')).to be(true)
    expect(described_class.enabled?('ANWAY_IN_PUMA' => 'false')).to be(false)
    expect { described_class.enabled?('ANWAY_IN_PUMA' => 'maybe') }.to raise_error(ArgumentError)
  end

  it 'starts the app binstub when it exists, and the gem command in other cases' do
    Dir.mktmpdir do |dir|
      expect(described_class.command(dir).last).to end_with('exe/anway')

      FileUtils.mkdir_p(File.join(dir, 'bin'))
      File.write(File.join(dir, 'bin/anway'), '')

      expect(described_class.command(dir)).to eq([Gem.ruby, File.join(dir, 'bin/anway')])
    end
  end

end
