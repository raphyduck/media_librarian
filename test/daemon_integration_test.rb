# frozen_string_literal: true

require 'socket'
require 'thread'
require 'timeout'
require 'yaml'
require 'json'
require 'net/http'
require 'fileutils'
require 'bcrypt'
require 'openssl'
require 'test_helper'
require_relative '../lib/simple_speaker'
require_relative '../app/daemon'
require_relative '../app/client'

class DaemonIntegrationTest < Minitest::Test
  def setup
    reset_librarian_state!
  end

  def teardown
    Daemon.stop if Daemon.running?
    @daemon_thread&.join
    @environment&.cleanup
    MediaLibrarian.application = nil
  end

  def test_http_jobs_execute_to_completion
    boot_daemon_environment

    response = Client.new.enqueue(['Library', 'noop'], wait: true)
    assert_equal 200, response['status_code']

    job = response.fetch('body').fetch('job')
    assert_equal 'finished', job['status']
    assert_equal ['Library', 'noop'], recorded_commands.first[:command]

    status = Client.new.status
    assert_equal 200, status['status_code']
    body = status.fetch('body')
    assert_kind_of Hash, body
    jobs = Array(body['jobs'])
    assert_equal 1, jobs.length
    job_payload = jobs.first
    assert_equal 'finished', job_payload['status']
    assert_empty Array(body['running'])
    assert_empty Array(body['queued'])
    finished_jobs = Array(body['finished'])
    assert_equal [job_payload['id']], finished_jobs.map { |job| job['id'] }
    queues = Array(body['queues'])
    assert_equal 1, queues.length
    queue_stats = queues.first
    assert_equal job_payload['queue'], queue_stats['queue']
    assert_equal 0, queue_stats['running']
    assert_equal 0, queue_stats['queued']
    assert_equal 1, queue_stats['finished']
    assert_equal 1, queue_stats['total']
  end

  def test_http_job_response_includes_command_output
    speaker = SimpleSpeaker::Speaker.new
    boot_daemon_environment(speaker: speaker)

    response = Client.new.enqueue(['Library', 'noop'], wait: true)
    job = response.fetch('body').fetch('job')

    output = job.fetch('output')
    refute_nil output
    assert_includes output, 'Running command:'
    assert_includes output, 'Library noop'
  end

  def test_jobs_can_be_inspected_and_daemon_stops_cleanly
    boot_daemon_environment

    response = Client.new.enqueue(['Library', 'noop'], wait: false)
    job = response.fetch('body').fetch('job')
    wait_for_job(job['id'])

    lookup = Client.new.job_status(job['id'])
    assert_equal 200, lookup['status_code']
    assert_equal job['id'], lookup.fetch('body').fetch('id')

    stop_response = Client.new.stop
    assert_equal 200, stop_response['status_code']
    @daemon_thread.join
    refute Daemon.running?
  end

  def test_stop_endpoint_requires_control_token
    token = 'integration-secret'
    boot_daemon_environment(control_token: token, authenticate: false)

    unauthorized = control_post('/stop')
    assert_equal 403, unauthorized[:status_code]

    stop_response = Client.new.stop
    assert_equal 200, stop_response['status_code']

    @daemon_thread.join
    refute Daemon.running?
  end

  def test_restart_endpoint_restarts_daemon
    boot_daemon_environment

    response = control_post('/restart')
    assert_equal 202, response[:status_code]

    wait_for_http_ready

    assert Daemon.running?
    status = Client.new.status
    assert_equal 200, status['status_code']
  end

  def test_running_job_can_be_cancelled_via_http
    boot_daemon_environment

    killed = []
    Daemon.stub(:kill, ->(jid:) { killed << jid }) do
      response = control_delete('/jobs/demo')
      assert_equal 200, response[:status_code]
      assert_equal 'cancelled', response.dig(:body, 'status')
    end

    assert_equal ['demo'], killed
  end

  def test_reload_refreshes_configuration_and_scheduler
    scheduler_name = 'reload_scheduler'

    boot_daemon_environment(scheduler: scheduler_name) do
      write_scheduler_template(scheduler_name, message: 'initial')
    end

    wait_for_recorded_command('--message=initial')

    write_config(queue_slots: 5, workers_pool_size: 3)
    write_scheduler_template(scheduler_name, message: 'updated')
    clear_recorded_commands

    assert Daemon.reload

    assert_equal 5, MediaLibrarian.application.queue_slots
    wait_for_recorded_command('--message=updated')
  end

  def test_logs_endpoint_returns_tail
    boot_daemon_environment

    log_dir = File.join(@environment.application.config_dir, 'log')
    FileUtils.mkdir_p(log_dir)
    log_path = File.join(log_dir, 'medialibrarian.log')
    error_path = File.join(log_dir, 'medialibrarian_errors.log')

    lines = Array.new(50) { |index| "line#{index}" }.join("\n") + "\n"
    File.write(log_path, lines)
    File.write(error_path, "error_line\n")

    response = control_get('/logs')
    assert_equal 200, response[:status_code]

    logs = response[:body].fetch('logs')
    assert_match(/line49/, logs.fetch('medialibrarian.log'))
    assert_equal "error_line\n", logs.fetch('medialibrarian_errors.log')
  end

  def test_config_endpoint_allows_read_and_write_with_reload
    boot_daemon_environment

    initial = control_get('/config')
    assert_equal 200, initial[:status_code]
    assert_includes initial[:body].fetch('content'), 'queue_slots'

    new_config = {
      'daemon' => {
        'workers_pool_size' => 4,
        'queue_slots' => 7
      }
    }.to_yaml

    update = control_put('/config', body: { 'content' => new_config })
    assert_equal 204, update[:status_code]
    assert_equal new_config, File.read(@environment.application.config_file)

    reload = control_post('/config/reload')
    assert_equal 204, reload[:status_code]
    assert_equal 7, MediaLibrarian.application.queue_slots

    invalid = control_put('/config', body: { 'content' => "daemon: [" })
    assert_equal 422, invalid[:status_code]
    assert_equal new_config, File.read(@environment.application.config_file)
  end

  def test_scheduler_endpoint_updates_template_via_http
    scheduler_name = 'http_scheduler'

    boot_daemon_environment(scheduler: scheduler_name) do
      write_scheduler_template(scheduler_name, message: 'initial')
    end

    wait_for_recorded_command('--message=initial')

    new_template = scheduler_template_yaml(message: 'updated')
    response = control_put('/scheduler', body: { 'content' => new_template })
    assert_equal 204, response[:status_code]
    assert_equal new_template, File.read(File.join(@environment.application.template_dir, "#{scheduler_name}.yml"))

    clear_recorded_commands

    reload_response = control_post('/scheduler/reload')
    assert_equal 204, reload_response[:status_code]

    wait_for_recorded_command('--message=updated')

    fetched = control_get('/scheduler')
    assert_equal 200, fetched[:status_code]
    assert_equal new_template, fetched[:body].fetch('content')
  end

  def test_scheduler_entries_can_be_enqueued_from_ui_payload
    scheduler_name = 'ui_scheduler'

    boot_daemon_environment(scheduler: scheduler_name) do
      template = {
        'periodic' => {
          'refresh_task' => {
            'command' => 'Library.noop',
            'every' => 0,
            'args' => { 'message' => 'from_ui' }
          }
        },
        'continuous' => {
          'watcher' => {
            'command' => ['Library', 'noop'],
            'args' => ['--flag=true']
          }
        }
      }
      path = File.join(@environment.application.template_dir, "#{scheduler_name}.yml")
      File.write(path, template.to_yaml)
    end

    stop_scheduler_thread
    clear_recorded_commands

    scheduler_response = control_get('/scheduler')
    assert_equal 200, scheduler_response[:status_code]
    entries = scheduler_response[:body].fetch('entries')

    periodic_payload = scheduler_payload_from_entry('refresh_task', entries.dig('periodic', 'refresh_task'), type: 'periodic')
    continuous_payload = scheduler_payload_from_entry('watcher', entries.dig('continuous', 'watcher'), type: 'continuous')

    assert_equal ['Library', 'noop', '--message=from_ui'], periodic_payload.fetch('command')
    assert_equal ['Library', 'noop', '--flag=true', '--continuous=1'], continuous_payload.fetch('command')

    response = control_post('/jobs', body: periodic_payload.merge('wait' => true))
    assert_equal 200, response[:status_code]

    job = response.dig(:body, 'job')
    refute_nil job
    assert_equal 'refresh_task', job['task']
    assert_equal periodic_payload.fetch('command'), recorded_commands.first[:command]
  end

  def test_template_endpoints_list_and_update_files
    boot_daemon_environment do
      create_yaml_file(@environment.application.template_dir, 'alpha.yml', 'value' => 'one')
      create_yaml_file(@environment.application.template_dir, 'beta.yml', 'value' => 'two')
    end

    listing = control_get('/templates')
    assert_equal 200, listing[:status_code]
    assert_equal %w[alpha.yml beta.yml], listing[:body].fetch('files')

    alpha_path = File.join(@environment.application.template_dir, 'alpha.yml')
    original = File.read(alpha_path)

    fetched = control_get('/templates/alpha.yml')
    assert_equal 200, fetched[:status_code]
    assert_equal original, fetched[:body].fetch('content')

    updated_content = { 'value' => 'updated' }.to_yaml
    updated = control_put('/templates/alpha.yml', body: { 'content' => updated_content })
    assert_equal 204, updated[:status_code]
    assert_equal updated_content, File.read(alpha_path)

    refetched = control_get('/templates/alpha.yml')
    assert_equal 200, refetched[:status_code]
    assert_equal updated_content, refetched[:body].fetch('content')
  end

  def test_template_commands_endpoint_returns_entries_from_templates
    boot_daemon_environment do
      create_yaml_file(
        @environment.application.template_dir,
        'custom.yml',
        {
          'periodic' => {
            'alpha' => { 'command' => 'library.fetch_media_box', 'queue' => 'custom' }
          },
          'continuous' => {
            'beta' => { 'command' => 'torrent.check_all_download' }
          }
        }
      )
    end

    response = control_get('/template_commands')
    assert_equal 200, response[:status_code]

    commands = response.fetch(:body).fetch('commands')
    alpha = commands.find { |entry| entry['name'] == 'alpha' }
    refute_nil alpha
    assert_equal %w[library fetch_media_box], alpha.fetch('command')
    assert_equal 'custom', alpha['queue']

    beta = commands.find { |entry| entry['name'] == 'beta' }
    refute_nil beta
    assert_equal %w[torrent check_all_download], beta.fetch('command')
    assert_equal 'torrenting', beta['queue']
  end

  def test_template_commands_endpoint_supports_array_root_templates
    boot_daemon_environment do
      create_yaml_file(
        @environment.application.template_dir,
        'array_root.yml',
        [
          { 'command' => 'torrent.search' }
        ]
      )
    end

    response = control_get('/template_commands')
    assert_equal 200, response[:status_code]

    commands = response.fetch(:body).fetch('commands')
    entry = commands.find { |item| item['name'] == 'array_root' }
    refute_nil entry
    assert_equal %w[torrent search], entry.fetch('command')
  end

  def test_tracker_endpoint_updates_registry_after_save
    boot_daemon_environment do
      create_yaml_file(@environment.application.tracker_dir,
                       'alpha.yml',
                       'api_url' => 'https://tracker.test',
                       'api_key' => 'initial')
      @environment.container.trackers = { 'alpha' => { 'api_key' => 'initial' } }
    end

    list = control_get('/trackers')
    assert_equal 200, list[:status_code]
    assert_equal ['alpha.yml'], list[:body].fetch('files')

    tracker_path = File.join(@environment.application.tracker_dir, 'alpha.yml')
    original = File.read(tracker_path)

    fetched = control_get('/trackers/alpha.yml')
    assert_equal 200, fetched[:status_code]
    assert_equal original, fetched[:body].fetch('content')

    updated_yaml = { 'api_url' => 'https://tracker.test', 'api_key' => 'updated' }.to_yaml
    response = control_put('/trackers/alpha.yml', body: { 'content' => updated_yaml })
    assert_equal 204, response[:status_code]
    assert_equal updated_yaml, File.read(tracker_path)

    expected = YAML.safe_load(updated_yaml, aliases: true) || {}
    assert_equal({ 'alpha' => expected }, @environment.container.trackers)

    refetched = control_get('/trackers/alpha.yml')
    assert_equal 200, refetched[:status_code]
    assert_equal updated_yaml, refetched[:body].fetch('content')
  end

  def test_tracker_info_endpoint_lists_templates_without_torznab
    boot_daemon_environment do
      create_yaml_file(@environment.application.tracker_dir, 'alpha.yml', 'url_template' => 'https://alpha/%title%')
      create_yaml_file(@environment.application.tracker_dir,
                       'beta.yml',
                       'api_url' => 'https://tracker.test',
                       'api_key' => 'secret',
                       'url_template' => 'https://beta/%imdbid%')
    end

    response = control_get('/trackers/info')
    assert_equal 200, response[:status_code]

    trackers = response[:body].fetch('trackers')
    assert_includes(trackers, { 'name' => 'alpha', 'url_template' => 'https://alpha/%title%' })
    assert_includes(trackers, { 'name' => 'beta', 'url_template' => 'https://beta/%imdbid%' })
  end

  def test_dashboard_interface_is_served_at_root
    boot_daemon_environment

    response = control_get_raw('/')
    assert_equal '200', response.code
    content_type = response['content-type'].to_s
    assert_includes content_type, 'text/html'
    assert_includes response.body, '<!DOCTYPE html>'
    assert_includes response.body, 'Media Librarian'
  end

  def test_dashboard_root_versions_every_local_asset
    boot_daemon_environment

    body = control_get_raw('/').body
    refute_includes body, '__APP_VERSION__'

    local_refs = body.scan(/(?:src|href)="([^"]+)"/).flatten.reject { |ref| ref.include?('://') }
    assert_operator local_refs.size, :>=, 5
    local_refs.each do |ref|
      assert_match(/\?v=\d{12}\z/, ref, "ressource sans version : #{ref}")
    end
    assert_equal 1, body.scan(/\?v=(\d{12})/).flatten.uniq.size
  end

  def test_session_authentication_enables_access
    boot_daemon_environment(authenticate: false)

    login = control_post('/session', body: {
                           'username' => @auth_credentials.fetch(:username),
                           'password' => @auth_credentials.fetch(:password)
                         })
    assert_equal 201, login[:status_code]
    refute_nil @session_cookie

    cookie_header = Array(login[:headers]['set-cookie']).first.to_s
    attributes = cookie_header.split(';').map { |entry| entry.strip.downcase }
    refute_includes attributes, 'secure'

    session = control_get('/session')
    assert_equal 200, session[:status_code]
    assert_equal @auth_credentials.fetch(:username), session.dig(:body, 'username')

    status = control_get('/status')
    assert_equal 200, status[:status_code]
  end

  def test_access_is_denied_without_session
    boot_daemon_environment(authenticate: false)

    unauthorized = control_get('/status')
    assert_equal 403, unauthorized[:status_code]

    forbidden = control_get('/session')
    assert_equal 403, forbidden[:status_code]

    authenticate_session

    authorized = control_get('/status')
    assert_equal 200, authorized[:status_code]
  end

  def test_api_token_support_remains_available
    boot_daemon_environment(authenticate: false)

    response = control_get('/status', token: @api_token)
    assert_equal 200, response[:status_code]

    reload = control_post('/config/reload', token: @api_token)
    assert_equal 204, reload[:status_code]
  end

  def test_api_token_rejected_outside_header
    boot_daemon_environment(authenticate: false)

    query_param = control_get("/status?token=#{@api_token}")
    assert_equal 400, query_param[:status_code]
    assert_equal({ 'error' => 'token_header_required' }, query_param[:body])

    body_param = control_post('/config/reload', body: { 'token' => @api_token })
    assert_equal 400, body_param[:status_code]
    assert_equal({ 'error' => 'token_header_required' }, body_param[:body])
  end

  def test_cli_uses_control_token_when_api_token_blank
    boot_daemon_environment(control_token: 'control-secret',
                            authenticate: false,
                            api_overrides: { 'api_token' => '' })

    client = Client.new
    assert_equal 'control-secret', client.instance_variable_get(:@control_token)

    response = client.enqueue(['daemon', 'status'], wait: false)
    assert_equal 200, response['status_code']
  end

  def test_cli_prefers_config_control_token_over_env_api_token
    boot_daemon_environment(control_token: 'control-secret',
                            authenticate: false,
                            api_overrides: { 'api_token' => '' })

    previous_api = ENV['MEDIA_LIBRARIAN_API_TOKEN']
    previous_api_exists = ENV.key?('MEDIA_LIBRARIAN_API_TOKEN')
    ENV['MEDIA_LIBRARIAN_API_TOKEN'] = 'stale-token'

    client = Client.new
    assert_equal 'control-secret', client.instance_variable_get(:@control_token)

    response = client.enqueue(['daemon', 'status'], wait: false)
    assert_equal 200, response['status_code']
  ensure
    if previous_api_exists
      ENV['MEDIA_LIBRARIAN_API_TOKEN'] = previous_api
    else
      ENV.delete('MEDIA_LIBRARIAN_API_TOKEN')
    end
  end

  def test_queue_slots_zero_allows_waiting_jobs_to_start
    dispatcher = BlockingArgsDispatch.new
    boot_daemon_environment(args_dispatch: dispatcher) do
      write_config(queue_slots: 0, workers_pool_size: 2)
      settings = SimpleConfigMan.load_settings(nil, @environment.application.config_file, nil)
      @environment.container.reload_config!(settings)
    end

    client = Client.new
    job_ids = []

    2.times do
      response = client.enqueue(['Library', 'noop'], wait: false)
      assert_equal 200, response['status_code']
      job_ids << response.dig('body', 'job', 'id')
    end

    dispatcher.wait_for_started(2)

    third = client.enqueue(['Library', 'noop'], wait: false)
    assert_equal 200, third['status_code']
    third_id = third.dig('body', 'job', 'id')
    refute_nil third_id

    dispatcher.release_next
    dispatcher.wait_for_started(3)

    dispatcher.release_all
    (job_ids + [third_id]).compact.each { |jid| wait_for_job(jid) }
  end

  def test_control_endpoints_remain_responsive_with_unbounded_queue
    dispatcher = BlockingArgsDispatch.new
    boot_daemon_environment(args_dispatch: dispatcher) do
      write_config(queue_slots: 1, workers_pool_size: 2)
      settings = SimpleConfigMan.load_settings(nil, @environment.application.config_file, nil)
      @environment.container.reload_config!(settings)
    end

    client = Client.new
    job_ids = []

    6.times do
      response = client.enqueue(['Library', 'noop'], wait: false)
      assert_equal 200, response['status_code']
      job_id = response.dig('body', 'job', 'id')
      refute_nil job_id
      job_ids << job_id
    end

    dispatcher.wait_for_started(2)
    assert_operator job_ids.size, :>, MediaLibrarian.application.queue_slots.to_i

    (job_ids.size - 2).times do |index|
      dispatcher.release_next
      dispatcher.wait_for_started(3 + index)
    end

    status_response = assert_control_responds_within { control_get('/status') }
    assert_equal 200, status_response[:status_code]

    stop_response = assert_control_responds_within { control_post('/stop') }
    assert_equal 200, stop_response[:status_code]
    assert_equal 'stopping', stop_response.dig(:body, 'status')

    dispatcher.release_all

    @daemon_thread.join if @daemon_thread
  end

  def test_logout_revokes_session
    boot_daemon_environment

    stale_cookie = @session_cookie
    refute_nil stale_cookie

    logout = control_delete('/session')
    assert_equal 204, logout[:status_code]
    assert_nil @session_cookie

    @session_cookie = stale_cookie
    forbidden = control_get('/status')
    assert_equal 403, forbidden[:status_code]
  ensure
    @session_cookie = nil
  end

  def test_session_cookie_survives_daemon_restart
    boot_daemon_environment

    original_cookie = @session_cookie
    refute_nil original_cookie

    restart = control_post('/restart')
    assert_equal 202, restart[:status_code]

    wait_for_http_ready

    status = control_get('/status')
    assert_equal 200, status[:status_code]

    session = control_get('/session')
    assert_equal 200, session[:status_code]
    assert_equal @auth_credentials.fetch(:username), session.dig(:body, 'username')
  end

  def test_expired_session_cookie_is_rejected
    boot_daemon_environment

    raw_cookie = @session_cookie.split('=', 2).last
    payload = Daemon.send(:decode_session_cookie, raw_cookie)
    secret = Daemon.send(:session_secret)
    refute_nil payload
    refute_nil secret

    expired_payload = payload.merge('expires_at' => (Time.now.utc - 60).iso8601)
    @session_cookie = "#{Daemon::SESSION_COOKIE_NAME}=#{Daemon.send(:encode_session_data, expired_payload, secret)}"

    forbidden = control_get('/status')
    assert_equal 403, forbidden[:status_code]
  ensure
    @session_cookie = nil
  end

  def test_session_secret_differs_from_password_hash
    boot_daemon_environment(authenticate: false)

    secret = Daemon.send(:session_secret)
    password_hash = @environment.application.api_option.dig('auth', 'password_hash')

    assert File.file?(File.join(@environment.application.config_dir, 'session_secret'))
    refute_nil secret
    refute_equal password_hash, secret
  end

  def test_websocket_status_upgrade_streams_initial_status_frame
    boot_daemon_environment(authenticate: false)
    authenticate_session

    response_head, frame = websocket_upgrade_response('/ws?stream=status', cookie: @session_cookie)

    assert_includes response_head, '101 Switching Protocols'
    assert_match(/Sec-WebSocket-Accept:/i, response_head)
    assert_equal 0x1, frame[:opcode]

    message = JSON.parse(frame[:payload])
    assert_equal 'status', message['type']
    assert_kind_of Hash, message['data']
  end

  def test_https_websocket_status_upgrade_streams_initial_status_frame
    boot_daemon_environment(authenticate: false,
                            api_overrides: { 'ssl_enabled' => true, 'ssl_verify_mode' => 'none' })
    authenticate_session

    response_head, frame = websocket_upgrade_response('/ws?stream=status', cookie: @session_cookie)

    assert_includes response_head, '101 Switching Protocols'
    assert_match(/Sec-WebSocket-Accept:/i, response_head)
    assert_equal 0x1, frame[:opcode]

    message = JSON.parse(frame[:payload])
    assert_equal 'status', message['type']
    assert_kind_of Hash, message['data']
  end

  def test_websocket_status_stream_remains_active_across_multiple_reads
    boot_daemon_environment(authenticate: false)
    authenticate_session

    header, socket, buffer = websocket_upgrade_stream('/ws?stream=status', cookie: @session_cookie)
    assert_includes header, '101 Switching Protocols'

    frames = []
    Timeout.timeout(8) do
      while frames.size < 3
        frame, buffer = read_websocket_frame_with_buffer(socket, buffer)
        message = JSON.parse(frame[:payload])
        next unless %w[status hb].include?(message['type'])

        frames << message
      end
    end

    assert_equal 'status', frames.first['type']
    assert frames.drop(1).all? { |message| %w[status hb].include?(message['type']) }
  ensure
    socket&.close unless socket&.closed?
  end

  def test_https_control_server_serves_requests
    boot_daemon_environment(api_overrides: { 'ssl_enabled' => true, 'ssl_verify_mode' => 'none' })

    login = authenticate_session
    cookie_header = Array(login[:headers]['set-cookie']).first.to_s
    attributes = cookie_header.split(';').map { |entry| entry.strip.downcase }
    assert_includes attributes, 'secure'

    response = control_get('/status')
    assert_equal 200, response[:status_code]
    assert_equal 'https', control_uri('/status').scheme
  end

  class BlockingArgsDispatch < TestSupport::Fakes::ArgsDispatch
    def initialize
      super
      @mutex = Mutex.new
      @condition = ConditionVariable.new
      @started = 0
      @released = 0
      @release_queue = Queue.new
    end

    def dispatch(*args, &block)
      @mutex.synchronize do
        @started += 1
        @condition.broadcast
      end
      @release_queue.pop
      super
    ensure
      @mutex.synchronize do
        @released += 1
      end
    end

    def wait_for_started(count, timeout: 5)
      deadline = Time.now + timeout
      @mutex.synchronize do
        while @started < count
          remaining = deadline - Time.now
          raise Timeout::Error, 'jobs did not start before timeout' if remaining <= 0
          @condition.wait(@mutex, remaining)
        end
      end
    end

    def release_next
      @release_queue << true
    end

    def release_all
      pending = nil
      @mutex.synchronize do
        pending = @started - @released
      end
      pending = 0 if pending.negative?
      pending.times { @release_queue << true }
    end
  end

  private

  def boot_daemon_environment(scheduler: nil, control_token: nil, authenticate: true, credentials: default_credentials, api_overrides: {}, **environment_overrides)
    @booted_scheduler = scheduler
    credentials = credentials.dup
    @auth_credentials = credentials
    @session_cookie = nil
    @api_token = nil
    @environment = build_stubbed_environment(**environment_overrides)
    MediaLibrarian.application = @environment.application
    Daemon.configure(app: @environment.application)
    Client.configure(app: @environment.application)

    override_port(control_token: control_token, credentials: credentials, api_overrides: api_overrides)

    yield if block_given?

    Librarian.new(container: @environment.container, args: [])

    @daemon_thread = Thread.new do
      Daemon.start(scheduler: scheduler, daemonize: false)
    end

    wait_for_http_ready
    authenticate_session if authenticate
  end

  def assert_control_responds_within(timeout: 1)
    result = nil
    Timeout.timeout(timeout) { result = yield }
    result
  rescue Timeout::Error
    flunk("control endpoint did not respond within #{timeout} seconds")
  end

  def override_port(control_token: nil, credentials: default_credentials, api_overrides: {})
    port = free_port
    token = control_token || 'integration-token'
    hashed_password = BCrypt::Password.create(credentials.fetch(:password)).to_s
    options = {
      'bind_address' => '127.0.0.1',
      'listen_port' => port,
      'auth' => {
        'username' => credentials.fetch(:username),
        'password_hash' => hashed_password
      },
      'api_token' => token,
      'control_token' => token
    }
    options.merge!(api_overrides) do |key, base_value, override_value|
      if base_value.is_a?(Hash) && override_value.is_a?(Hash)
        base_value.merge(override_value)
      else
        override_value
      end
    end
    @api_token = token

    config_path = @environment.application.api_config_file
    payload = stringify_keys(options)
    File.write(config_path, payload.to_yaml)

    @environment.container.reload_api_option!
  end

  def recorded_commands
    @environment.application.args_dispatch.dispatched_commands
  end

  def clear_recorded_commands
    recorded_commands.clear
  end

  def wait_for_http_ready
    Timeout.timeout(10) do
      loop do
        response = Client.new.status
        break if response['status_code'] == 200

        sleep 0.05
      rescue Errno::ECONNREFUSED, OpenSSL::SSL::SSLError
        sleep 0.05
      end
    end
  end

  def wait_for_job(job_id, acceptable_statuses: ['finished'])
    Timeout.timeout(10) do
      loop do
        response = Client.new.job_status(job_id)
        status = response.dig('body', 'status')
        if response['status_code'] == 200 && acceptable_statuses.include?(status)
          break
        end
        sleep 0.05
      end
    end
  end

  def wait_for_recorded_command(argument)
    Timeout.timeout(10) do
      loop do
        Daemon.schedule(@booted_scheduler) if @booted_scheduler
        enqueue_from_scheduler_template if @booted_scheduler && recorded_commands.empty?
        break if recorded_commands.any? { |entry| Array(entry[:command]).include?(argument) }

        sleep 0.05
      end
    end
  end

  def enqueue_from_scheduler_template
    return unless @environment&.application

    template = @environment.application.args_dispatch.load_template(@booted_scheduler, @environment.application.template_dir)
    %w[periodic continuous].each do |type|
      entries = template[type]
      next unless entries

      entries.each do |name, params|
        payload = scheduler_payload_from_entry(name, params, type: type)
        next if payload['command'].nil? || payload['command'].empty?

        Daemon.enqueue(
          args: payload['command'],
          queue: payload['queue'] || name,
          task: payload['task'] || name,
          wait_for_capacity: true,
          capture_output: true,
        )
      end
    end
  end

  def scheduler_payload_from_entry(name, entry, type: '')
    base_command =
      case entry&.dig('command')
      when Array
        entry['command'].map(&:to_s)
      else
        entry.to_h.fetch('command', '').to_s.split('.')
      end

    args =
      case entry&.dig('args')
      when Array
        entry['args'].map(&:to_s)
      when Hash
        entry['args'].map { |key, value| "--#{key}=#{value}" }
      else
        []
      end

    args << '--continuous=1' if type == 'continuous'

    {
      'command' => base_command + args,
      'task' => name,
      'queue' => entry.to_h.fetch('queue', nil)
    }.compact
  end

  def stop_scheduler_thread
    scheduler = Daemon.instance_variable_get(:@scheduler)
    scheduler&.shutdown
    scheduler&.wait_for_termination
    Daemon.instance_variable_set(:@scheduler, nil)
  end

  def write_config(queue_slots:, workers_pool_size:)
    config = SimpleConfigMan::DEFAULT_SETTINGS.merge(
      'daemon' => {
        'workers_pool_size' => workers_pool_size,
        'queue_slots' => queue_slots
      }
    )
    File.write(@environment.application.config_file, config.to_yaml)
  end

  def write_scheduler_template(name, message:)
    template = {
      'periodic' => {
        'reload_task' => {
          'command' => 'Library.noop',
          'every' => '1 minutes',
          'args' => {
            'message' => message
          }
        }
      }
    }

    path = File.join(@environment.application.template_dir, "#{name}.yml")
    File.write(path, template.to_yaml)
  end

  def scheduler_template_yaml(message:)
    {
      'periodic' => {
        'reload_task' => {
          'command' => 'Library.noop',
          'every' => '1 minutes',
          'args' => {
            'message' => message
          }
        }
      }
    }.to_yaml
  end

  def create_yaml_file(directory, name, contents)
    FileUtils.mkdir_p(directory)
    File.write(File.join(directory, name), contents.to_yaml)
  end

  def default_credentials
    { username: 'operator', password: 'secret-pass' }
  end

  def free_port
    TCPServer.open('127.0.0.1', 0) { |server| server.addr[1] }
  end

  def websocket_upgrade_response(path, cookie: nil)
    header, socket, payload = websocket_upgrade_stream(path, cookie:)
    [header, read_websocket_frame(socket, payload.to_s.b)]
  ensure
    socket&.close unless socket&.closed?
  end

  def websocket_upgrade_stream(path, cookie: nil)
    socket = open_control_socket
    key = Base64.strict_encode64(Random.bytes(16))
    request = [
      "GET #{path} HTTP/1.1",
      "Host: #{@environment.application.api_option['bind_address']}:#{@environment.application.api_option['listen_port']}",
      'Upgrade: websocket',
      'Connection: Upgrade',
      "Sec-WebSocket-Key: #{key}",
      'Sec-WebSocket-Version: 13'
    ]
    request << "Cookie: #{cookie}" if cookie
    socket.write(request.join("\r\n") + "\r\n\r\n")

    response = +''
    response << socket.readpartial(1024) until response.include?("\r\n\r\n")

    header, payload = response.split("\r\n\r\n", 2)
    [header, socket, payload.to_s.b]
  end

  def open_control_socket
    tcp_socket = TCPSocket.new(@environment.application.api_option['bind_address'],
                               @environment.application.api_option['listen_port'])
    return tcp_socket unless control_ssl_enabled?

    context = OpenSSL::SSL::SSLContext.new
    context.verify_mode = resolve_control_verify_mode(@environment.application.api_option['ssl_verify_mode'])
    ssl_socket = OpenSSL::SSL::SSLSocket.new(tcp_socket, context)
    ssl_socket.sync_close = true
    ssl_socket.hostname = @environment.application.api_option['bind_address'] if ssl_socket.respond_to?(:hostname=)
    ssl_socket.connect
    ssl_socket
  end

  def read_websocket_frame(socket, buffer = ''.b)
    read_websocket_frame_with_buffer(socket, buffer).first
  end

  def read_websocket_frame_with_buffer(socket, buffer = ''.b)
    first_byte, buffer = read_from_socket(socket, buffer, 1)
    second_byte, buffer = read_from_socket(socket, buffer, 1)
    raise 'missing websocket frame' if first_byte.nil? || second_byte.nil?

    length = second_byte.getbyte(0) & 0x7f
    if length == 126
      extended, buffer = read_from_socket(socket, buffer, 2)
      length = extended.unpack1('n')
    elsif length == 127
      extended, buffer = read_from_socket(socket, buffer, 8)
      length = extended.unpack1('Q>')
    end

    payload, buffer = read_from_socket(socket, buffer, length)
    [{
      fin: (first_byte.getbyte(0) & 0x80) != 0,
      opcode: first_byte.getbyte(0) & 0x0f,
      payload: payload
    }, buffer]
  end

  def read_from_socket(socket, buffer, length)
    while buffer.bytesize < length
      buffer << socket.readpartial(1024)
    end

    [buffer.byteslice(0, length), buffer.byteslice(length..) || ''.b]
  end

  def control_get(path, token: nil, headers: nil)
    perform_control_request(Net::HTTP::Get, path, headers: headers, token: token)
  end

  def control_put(path, body:, token: nil, headers: nil)
    perform_control_request(Net::HTTP::Put, path, body: body, headers: headers, token: token)
  end

  def control_post(path, body: nil, token: nil, headers: nil)
    perform_control_request(Net::HTTP::Post, path, body: body, headers: headers, token: token)
  end

  def control_delete(path, body: nil, token: nil, headers: nil)
    perform_control_request(Net::HTTP::Delete, path, body: body, headers: headers, token: token)
  end

  def control_get_raw(path)
    uri = control_uri(path)
    request = Net::HTTP::Get.new(uri)
    Net::HTTP.start(uri.hostname, uri.port, **control_http_options) do |http|
      http.request(request)
    end
  end

  def stringify_keys(value)
    case value
    when Hash
      value.each_with_object({}) do |(key, val), memo|
        memo[key.to_s] = stringify_keys(val)
      end
    when Array
      value.map { |entry| stringify_keys(entry) }
    else
      value
    end
  end

  def perform_control_request(klass, path, body: nil, headers: nil, token: nil)
    uri = control_uri(path)
    request = klass.new(uri)
    Array(headers).each do |key, value|
      request[key] = value
    end
    request['Cookie'] = @session_cookie if @session_cookie
    request['X-Control-Token'] = token if token
    if body
      request['Content-Type'] ||= 'application/json'
      request.body = JSON.dump(body)
    end

    Net::HTTP.start(uri.hostname, uri.port, **control_http_options) do |http|
      response = http.request(request)
      store_session_cookie(response)
      parse_control_response(response)
    end
  end

  def parse_control_response(response)
    raw = response.body.to_s
    parsed = if raw.empty?
               nil
             else
               JSON.parse(raw)
             end
    { status_code: response.code.to_i, body: parsed, headers: response.each_header.to_h }
  rescue JSON::ParserError
    { status_code: response.code.to_i, body: raw, headers: response.each_header.to_h }
  end

  def store_session_cookie(response)
    cookies = response.get_fields('set-cookie') || []
    session_cookie = cookies.find { |cookie| cookie.start_with?("#{Daemon::SESSION_COOKIE_NAME}=") }
    return unless session_cookie

    value = session_cookie.split(';').first
    if value == "#{Daemon::SESSION_COOKIE_NAME}="
      @session_cookie = nil
    else
      @session_cookie = value
    end
  end

  def authenticate_session
    response = perform_control_request(
      Net::HTTP::Post,
      '/session',
      body: {
        'username' => @auth_credentials.fetch(:username),
        'password' => @auth_credentials.fetch(:password)
      }
    )
    assert_equal 201, response[:status_code], "Session authentication failed: #{response.inspect}"
    response
  end

  def control_uri(path)
    builder = control_ssl_enabled? ? URI::HTTPS : URI::HTTP
    clean_path, query = path.split('?', 2)

    uri = builder.build(
      host: @environment.application.api_option['bind_address'],
      port: @environment.application.api_option['listen_port'],
      path: clean_path
    )
    uri.query = query if query
    uri
  end

  def control_ssl_enabled?
    value = @environment.application.api_option['ssl_enabled']
    case value
    when true then true
    when false, nil then false
    when String then value.match?(/\A(true|1|yes|on)\z/i)
    when Numeric then !value.zero?
    else
      !!value
    end
  end

  def control_http_options
    return {} unless control_ssl_enabled?

    options = { use_ssl: true }
    verify_mode = resolve_control_verify_mode(@environment.application.api_option['ssl_verify_mode'])
    options[:verify_mode] = verify_mode unless verify_mode.nil?

    ca_path = @environment.application.api_option['ssl_ca_path']
    if ca_path && !ca_path.to_s.empty?
      if File.directory?(ca_path)
        options[:ca_path] = ca_path
      elsif File.file?(ca_path)
        options[:ca_file] = ca_path
      end
    end

    options
  end

  def resolve_control_verify_mode(mode)
    return mode if mode.is_a?(Integer)

    case mode.to_s.downcase
    when '', 'none', 'off', 'false'
      OpenSSL::SSL::VERIFY_NONE
    when 'peer'
      OpenSSL::SSL::VERIFY_PEER
    when 'fail_if_no_peer_cert', 'force_peer', 'require'
      OpenSSL::SSL::VERIFY_PEER | OpenSSL::SSL::VERIFY_FAIL_IF_NO_PEER_CERT
    else
      OpenSSL::SSL::VERIFY_NONE
    end
  end
end
