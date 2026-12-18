require 'bundler/setup'

require 'sinatra'
require 'sinatra/reloader' if development?
require 'rack/attack'
require_relative './lib/abuse_middleware'

require_relative './boot'

disable :protection
set :host_authorization, { permitted_hosts: [] }

authenticated_request = lambda do |req|
  begin
    cookies = Rack::Utils.parse_cookies(req.env)
    return true if cookies['rack.session']

    auth_header = req.env['HTTP_AUTHORIZATION'].to_s
    return false if auth_header.empty?

    token_string = auth_header.sub(/\ABearer\s+/i, '').strip
    return false if token_string.empty?

    api_token = Tables::ApiToken.find_by_raw_token(token_string)
    api_token && !api_token.expired?
  rescue StandardError
    false
  end
end

use Rack::Attack
use Rack::AbuseMiddleware,
    redis: REDIS,
    limit: 30,
    window: 120,
    block_time: 3600,
    skip_if: authenticated_request

Rack::Attack.cache.store = ActiveSupport::Cache::RedisCacheStore.new(redis: REDIS)

# Rate limit all logged-out requests by IP (mostly to slow down crawlers)
# Note: Rack::Attack runs before Sinatra's session middleware, so we check
# for the session cookie to determine if a user is likely logged in.
Rack::Attack.throttle('req/ip', limit: 60, period: 60) do |req|
  unless req.path.start_with?('/images/', '/js/', '/station/') || req.path.end_with?('.css', '.js', '.png', '.ico')
    req.ip unless authenticated_request.call(req)
  end
end

# Rate limit login endpoints by IP
Rack::Attack.throttle('login/ip', limit: 5, period: 15.minutes) do |req|
  req.ip if (req.path == '/login' || req.path == '/api/auth/login') && req.post?
end

# Rate limit login endpoints by call sign
Rack::Attack.throttle('login/call_sign', limit: 5, period: 15.minutes) do |req|
  if req.post?
    if req.path == '/login'
      req.params['call_sign'].to_s.strip.downcase.presence
    elsif req.path == '/api/auth/login'
      body = req.env['rack.input'].read
      req.env['rack.input'] = StringIO.new(body)
      begin
        JSON.parse(body)['call_sign'].to_s.strip.downcase.presence
      rescue JSON::ParserError
        nil
      end
    end
  end
end

Rack::Attack.throttled_responder = lambda do |request|
  match_data = request.env['rack.attack.match_data'] || {}
  retry_after = (match_data[:period] || 60) - (Time.now.to_i % (match_data[:period] || 60))

  message = 'Too many requests. Please slow down.'

  headers = { 'retry-after' => retry_after.to_s }

  if request.env['HTTP_AUTHORIZATION'] || request.env['HTTP_ACCEPT']&.include?('application/json')
    headers['content-type'] = 'application/json'
    [429, headers, [{ error: message }.to_json]]
  else
    headers['content-type'] = 'text/html'
    [429, headers, ["<html><body><h1>#{message}</h1></body></html>"]]
  end
end

enable :sessions
set :session_secret, ENV.fetch('SESSION_SECRET') { SecureRandom.hex(64) }
set :sessions, same_site: :lax, expire_after: 365 * 24 * 60 * 60 # 1 year

set :static_cache_control, [:public, max_age: 60]

set :bind, '0.0.0.0'

CREATE_NET_REQUIRED_PARAMS = {
  club_id: {},
  net_name: { length: 32, format: /\A[A-Za-z0-9][A-Za-z0-9 \(\)-]*\z/, message: 'Net name must contain only letters, numbers, spaces, parentheses, and/or hyphens, and must start with a letter or number.' },
  net_password: { length: 20 },
  frequency: { length: 16 },
  band: { length: 10 },
  mode: { length: 10 },
  net_control: { length: 20 },
}

if development?
  Dir['./lib/**/*.rb'].each do |path|
    also_reload(path)
  end
end

before do
  if request.host == 'ragchew.app' || request.host == 'www.ragchew.app'
    halt erb(:app_landing, layout: false) if request.path == '/'

    redirect "https://ragchew.site#{request.fullpath}", 302
    return
  end

  if params[:domain] == 'ragchew.app'
    halt erb(:app_landing, layout: false) if request.path == '/'

    redirect 'https://ragchew.site/', 302
    return
  end
end

before do
  @user = get_user
  touch_user_activity!(@user) if @user
  if @user
    headers['X-RagChew-User'] = @user.call_sign
    headers['X-RagChew-Role'] = @user.admin? ? 'admin' : 'user'
  end
  @theme = request.env['HTTP_X_RAGCHEW_THEME'] || @user&.theme
  @for_mobile = request.env['HTTP_X_RAGCHEW_UI'] == 'mobile'
end

helpers do
  def nav
    if @user
      links = [
        "<a href='/user'>#{erb "<%== @user.call_sign %>"}</a>",
        "<a href='/favorites'>favorites</a>",
        @user.admin? ? "<a href='/admin'>admin</a>" : nil,
        (!@user.logging_net && !@user.net_creation_blocked?) ? "<a href='/create-net'>create net</a>" : nil,
        "<a href='/logout' data-method='post'>log out</a>"
      ].compact
    else
      links = [
        "<a href='/login'>log in</a>"
      ]
    end
    if @user&.logging_net && @net != @user.logging_net
      links << "logging: <a href='/net/#{url_escape @user.logging_net.name}' class='warning'>#{erb "<%== @user.logging_net.name %>"}</a>"
    end
    erb :_nav, locals: { links: }
  end

  def format_time(ts, time_only: false)
    return '' unless ts

    "<span class='time #{time_only ? 'time-only' : ''}' title='#{distance_of_time_in_words(ts, Time.now)} ago' data-time='#{ts.strftime('%Y-%m-%dT%H:%M:%S.000Z')}'>#{ts.strftime('%Y-%m-%d %H:%M:%S UTC')}</span>"
  end

  def download_date
    Time.now.in_time_zone('America/Chicago').strftime('%Y-%m-%d')
  end

  def url_escape(s)
    CGI.escape(s.to_s)
  end

  def canonical_net_path(canonical_net)
    "/net/#{url_escape(canonical_net.canonical_name)}"
  end

  def canonical_url
    path = if request.path.start_with?('/net/') && params[:name]
             name = @canonical_net&.canonical_name || params[:name]
             "/net/#{url_escape(name)}"
           else
             request.path
           end
    "#{BASE_URL}#{path}"
  end

  def make_url_safe_for_html_attribute(s)
    s.to_s.gsub('"', '%22')
  end

  def make_value_safe_for_html_attribute(s)
    s.to_s.gsub('"', '&#34;')
  end

  def pretty_url(url)
    url.sub(/^https?:\/\//, '').sub(/\/$/, '')
  end

  def development?
    ENV['RACK_ENV'] == 'development'
  end

  def pluralize(word, count)
    if count == 1
      word
    else
      "#{word}s"
    end
  end

  def club_logo_image_tag(club, class_name: nil)
    return unless club&.logo_url.present?

    "<a href=\"/group/#{url_escape(club.name)}\">" \
      "<img class='club-logo #{class_name}'" \
      "src=\"#{make_url_safe_for_html_attribute(club.logo_url)}\"/>" \
      '</a>'
  end

  def is_admin?
    @user&.admin?
  end

  def has_net_logger_role?
    @user&.net_logger?
  end

  def json_for_html_attribute(hash)
    hash.to_json.gsub('&', '&amp;').gsub('"', '&quot;')
  end

  def script_tag(filename)
    ts = File.stat(File.join('public', filename)).mtime.to_i
    "<script type=\"module\" src=\"/#{filename}?_ts=#{ts}\"></script>"
  end

  def style_tag(filename)
    ts = File.stat(File.join('public', filename)).mtime.to_i
    "<link rel=\"stylesheet\" href=\"/#{filename}?_ts=#{ts}\"/>"
  end

  def canonical_name_order_sql(table_name)
    Arel.sql("LOWER(COALESCE(canonical_nets.canonical_name, #{table_name}.name))")
  end

  def pusher_url
    @pusher_url ||= URI.parse(ENV.fetch('PUSHER_URL'))
  end

  def pusher_key = pusher_url.user

  def pusher_cluster
    @pusher_cluster ||= pusher_url.host.split('.').first.split('-').last
  end

  def club_noun
    if @club && @club.full_name.to_s =~ /club/i
      'club'
    else
      'group'
    end
  end

  def hours_in_range(range)
    return to_enum(__method__, range) unless block_given?

    t = range.begin.beginning_of_hour
    while t < range.end
      yield t
      t += 1.hour
    end
  end

  def dates_in_range(range)
    return to_enum(__method__, range) unless block_given?

    t = range.begin.beginning_of_day
    while t < range.end
      yield t
      t = (t + 1.day).beginning_of_day
    end
  end

  def weeks_in_range(range)
    return to_enum(__method__, range) unless block_given?

    t = range.begin.beginning_of_week
    while t < range.end
      yield t
      t = (t + 1.week).beginning_of_week
    end
  end

  def stat_values_by_week(weeks, names)
    names = Array(names)
    records = Tables::Stat.where(name: names, period: weeks).to_a.index_by do |record|
      [record.period, record.name]
    end
    weeks.map do |week|
      period = week.beginning_of_week
      value = nil
      names.each do |name|
        record = records[[period, name]]
        if record
          value = record.value
          break
        end
      end
      value || 0
    end
  end

  def active_user_count(column_name, since:)
    Tables::User.where("#{column_name} > ?", since).count
  end

  def touch_timestamp!(record, column_name, now: Time.now)
    current_value = record.public_send(column_name)
    return if current_value && now - current_value < 20.minutes

    record.update!(column_name => now)
  end

  def touch_user_activity!(user, now: Time.now)
    case request.env['ragchew.auth_type']
    when 'bearer'
      touch_timestamp!(user, :last_mobile_active_at, now:)
    when 'session'
      touch_timestamp!(user, :last_web_active_at, now:)
    end
  end

  def sort_heading(column, label, other_attributes = [])
    query = other_attributes.map do |attr|
      "#{attr}=#{url_escape params[attr]}"
    end.join('&')
    direction = params[:sort].to_s =~ /^#{column}(?! desc)/ ? 'desc' : 'asc'
    if params[:sort].to_s.start_with?(column)
      arrow = direction == 'asc' ? '↑' : '↓'
    end
    "<a href=\"?#{query}&sort=#{column} #{direction}\">#{label}</a> #{arrow}"
  end

  def admin_table_klass(table_name)
    Tables.const_get(table_name.classify)
  rescue NameError
    halt 404, 'table not found'
  end

  def admin_table_attributes_from_params(klass, raw_attributes)
    columns = klass.columns.index_by(&:name)

    raw_attributes.to_h.each_with_object({}) do |(name, raw_value), attrs|
      next unless columns.key?(name)

      column = columns[name]
      value = raw_value
      value = nil if value == '' && ![:string, :text].include?(column.type)
      attrs[name] = klass.type_for_attribute(name).cast(value)
    end
  end
end

include DOTIW::Methods

ENV['TZ'] = 'UTC'

MAX_FAVORITES = 50
BASE_URL = ENV['BASE_URL'] || 'https://ragchew.site'
SUPPORT_EMAIL = ENV['SUPPORT_EMAIL'] || 'tim@timmorgan.org'
ONE_PIXEL_IMAGE = File.read(File.expand_path('./public/images/1x1.png', __dir__))

get '/.well-known/apple-app-site-association' do
  content_type 'application/json'
  '{"webcredentials":{"apps":["U244D4WPSF.org.timmorgan.ragchewapp"]}}'
end

get '/' do
  @homepage = true
  frequency_order_cast = Arel.sql('CAST(frequency AS DOUBLE)')
  band_order_cast = Arel.sql("CAST(REPLACE(REPLACE(band, '70cm', '0'), 'm', '') AS UNSIGNED)")
  order = case params[:order]
          when 'name', nil
            { canonical_name_order_sql('nets') => :asc }
          when 'frequency'
            { frequency_order_cast => :asc }
          when 'mode,frequency'
            { mode: :asc, frequency_order_cast => :asc }
          when 'band,frequency'
            { band_order_cast => :asc, frequency_order_cast => :asc }
          when 'started_at'
            { started_at: :desc }
          end
  service = NetList.new
  @nets = service.list(order:)
  @last_updated_at = Tables::Server.maximum(:net_list_fetched_at)
  @update_interval = 30
  @update_backoff = 5
  @centers = net_centers(@nets)
  erb :index
end

get '/api/user' do
  content_type 'application/json'
  { user: @user }.to_json
end

get '/api/nets' do
  content_type 'application/json'
  service = NetList.new
  nets = service.list(order: { canonical_name_order_sql('nets') => :asc })
  centers = net_centers(nets)
  {
    nets:,
    centers:,
  }.to_json
end

get '/about' do
  erb :about
end

get '/support' do
  @page_title = 'Support'
  erb :support
end

get '/privacy' do
  @page_title = 'Privacy Policy'
  erb :privacy
end

get '/net/:name' do
  params[:name] = CGI.unescape(params[:name])
  @canonical_net = CanonicalNetResolver.resolve(params[:name])
  service = NetInfo.new(name: params[:name])

  service.update!
  @net = service.net
  @canonical_net ||= @net.canonical_net
  @page_title = @canonical_net&.canonical_name || @net.name

  if @user&.monitoring_net == @net
    @user.update!(monitoring_net_last_refreshed_at: Time.now)
  end

  if @user
    @is_logger = @user.logging_net == @net
    @messages = @net.messages.order(:sent_at).to_a
    @monitors = @net.monitors.order(:call_sign).to_a
    @favorites = @user.favorites.pluck(:call_sign)
    @favorited_net = @user.favorite_nets.where(canonical_net_id: @canonical_net&.id).any?
    @blocked_stations = @user.blocked_stations.pluck(:call_sign)
    @net_blocked_stations = @is_logger ? @net.blocked_stations.pluck(:call_sign) : []
    @last_updated_at = @net.fully_updated_at
    @update_interval = Tables::Net::UPDATE_INTERVAL_IN_SECONDS + 1
    erb :net
  else
    @is_logger = false
    @checkin_count = @net.checkins.count
    @message_count = @net.messages.count
    @monitor_count = @net.monitors.count
    erb :net_limited
  end
rescue NetInfo::NotFoundError
  @net_count = Tables::Net.count
  if Tables::BlockedNet.blocked?(params[:name])
    @name = nil
  else
    @canonical_net = CanonicalNetResolver.resolve(params[:name])
    @closed_net = if @canonical_net
                    @canonical_net.representative_closed_net
                  else
                    Tables::ClosedNet.where(name: params[:name]).order(started_at: :desc).first
                  end
    @page_title = @name = @canonical_net&.canonical_name || @closed_net&.name
  end
  if @closed_net
    @canonical_net ||= @closed_net.canonical_net
    @favorited_net = @user.favorite_nets.where(canonical_net_id: @canonical_net&.id).any? if @user
    @checkin_count = @closed_net.checkin_count
    @message_count = @closed_net.message_count
    @monitor_count = @closed_net.monitor_count
    if request.xhr?
      # force JS to reload page
      status 404
      'net is closed'
    else
      erb :closed_net
    end
  else
    status 404
    erb :missing_net
  end
end

get '/api/net_id/:name' do
  content_type 'application/json'

  params[:name] = CGI.unescape(params[:name])
  canonical_net = CanonicalNetResolver.resolve(params[:name])
  if (net = canonical_net&.representative_active_net)
    { id: net.id, canonicalNetId: canonical_net.id }.to_json
  else
    status 404
    if canonical_net && (closed_net = canonical_net.representative_closed_net)
      { error: "net closed", closedNetId: closed_net.id, canonicalNetId: canonical_net.id }.to_json
    else
      { error: "not found" }.to_json
    end
  end
end

get '/api/net/:id/details' do
  content_type 'application/json'

  service = NetInfo.new(id: params[:id])

  service.update!
  net = service.net

  checkins = net.checkins.order(:num).to_a
  coords = checkins.filter_map do |checkin|
    lat, lon = GridSquare.new(checkin.grid_square).to_a
    if lat && lon
      { lat:, lon:, callSign: checkin.call_sign, name: checkin.name }
    end
  end
  messagesCount = net.messages.count
  monitors = net.monitors.order(:call_sign).to_a

  unless @user
    if net.show_circle?
      circle = {
        latitude: net.center_latitude,
        longitude: net.center_longitude,
        radius: net.center_radius
      }
    end
    return {
      net:,
      checkinCount: checkins.size,
      messagesCount:,
      monitorCount: monitors.size,
      circle:
    }.to_json
  end

  monitoring_this_net = @user.monitoring_net == net
  if monitoring_this_net
    @user.update!(monitoring_net_last_refreshed_at: Time.now)
  end

  messages = monitoring_this_net ? net.messages.visible_to(@user).includes(:message_reactions).order(:sent_at).to_a : []
  favorites = @user.favorites.pluck(:call_sign)
  favorited_net = @user.favorite_nets.where(canonical_net_id: net.canonical_net_id).any?

  {
    net:,
    canonicalNet: net.canonical_net,
    checkins:,
    coords:,
    messages: messages.as_json(include_reactions: true),
    messagesCount:,
    monitors:,
    favorites:,
    favoritedNet: favorited_net,
    lastUpdatedAt: net.updated_at.rfc3339,
    monitoringThisNet: monitoring_this_net,
    timeFormat: @user.time_format,
  }.to_json
rescue NetInfo::NotFoundError
  status 404
  content_type 'application/json'
  { error: 'net not found' }.to_json
end

get '/net/:id/log' do
  require_user!

  service = NetInfo.new(id: params[:id])

  content_type 'text/plain'
  attachment "#{service.name_safe_for_filename}-#{download_date}.log"
  service.to_log
rescue NetInfo::NotFoundError
  status 404
  erb :missing_net
end

get '/net/:id/chat' do
  require_user!

  service = NetInfo.new(id: params[:id])
  halt 403 unless @user.monitoring_net == service.net

  messages = service.net.messages.visible_to(@user).order(:sent_at)

  content_type 'text/plain'
  attachment "#{service.name_safe_for_filename}-Blue-Screen-Chat-#{download_date}.txt"
  service.to_chat_log
rescue NetInfo::NotFoundError
  status 404
  erb :missing_net
end

get '/create-net' do
  require_user!

  if @user.net_creation_blocked?
    status 403
    return "Net creation is unavailable."
  end

  check_if_already_started_a_net!(@user)

  @my_clubs = @user.clubs
  erb :create_net
end

post '/api/create-net' do
  content_type 'application/json'
  payload = params.merge(JSON.parse(request.body.read)).transform_keys(&:to_sym)
  require_net_logger_role!

  if @user.net_creation_blocked?
    status 403
    return { error: "Net creation is unavailable." }.to_json
  end

  check_if_already_started_a_net!(@user)

  missing = CREATE_NET_REQUIRED_PARAMS.keys.reject do |param|
    payload[param].present?
  end

  if missing.any?
    status 400
    return { error: "Some required fields are missing: #{missing.join(', ')}.", fields: missing }.to_json
  end

  club = nil
  if payload[:club_id].present? && payload[:club_id] != 'no_club'
    club = Tables::Club.find(payload[:club_id])
    unless club.club_members.where(user_id: @user.id).any?
      status 400
      return { error: 'You are not a member of this club.' }.to_json
    end
  end

  CREATE_NET_REQUIRED_PARAMS.each do |param, requirements|
    next unless (length = requirements[:length])

    if payload[param].size > length
      status 400
      return { error: "#{param} is too long.", fields: [param] }.to_json
    end
  end

  CREATE_NET_REQUIRED_PARAMS.each do |param, requirements|
    next unless (format = requirements[:format])

    if payload[param] !~ format
      status 400
      return { error: "#{param} contains characters not allowed.", fields: [param] }.to_json
    end
  end

  if Tables::Net.where(name: payload[:net_name]).exists?
    status 400
    return { error: 'A net with this name is already in progress.', fields: [:net_name] }.to_json
  end

  NetInfo.create!(
    club:,
    name: payload[:net_name],
    password: payload[:net_password],
    frequency: payload[:frequency],
    net_control: payload[:net_control],
    user: @user,
    mode: payload[:mode],
    band: payload[:band],
    blocked_stations: payload[:blocked_stations],
  )

  NetInfo.new(name: payload[:net_name]).monitor!(user: @user)

  redirect "/net/#{url_escape payload[:net_name]}"
rescue NetInfo::CouldNotCreateError, NetInfo::CouldNotFindAfterCreationError, NetInfo::ServerError => e
  status 502
  { error: e.message }.to_json
rescue StandardError => e
  Honeybadger.notify(e, context: {
    user_id: @user&.id,
    call_sign: @user&.call_sign,
    club_id: payload&.dig(:club_id),
    net_name: payload&.dig(:net_name),
  })
  status 500
  { error: 'Unable to start net. Please try again. If it still fails, contact support.' }.to_json
end

post '/start-logging/:id' do
  require_net_logger_role!

  if @user.logging_net
    halt 401, 'already logging a net'
  end

  net_service = NetInfo.new(id: params[:id])
  @net = net_service.net
  halt 403, 'External nets are read-only.' unless @net.local_net?
  unless @user.can_log_for_club?(@net.club)
    halt 401, 'not authorized'
  end

  net_service = NetInfo.start_logging!(id: @net.id, password: params[:net_password], user: @user)
  redirect "/net/#{url_escape net_service.name}"
rescue NetInfo::PasswordIncorrectError
  halt 401, 'incorrect password'
rescue NetInfo::NotFoundError
  halt 404, 'net not found'
end

post '/stop-logging/:id' do
  require_user!

  @user.update!(logging_net: nil, logging_password: nil)
  net_service = NetInfo.new(id: params[:id])
  redirect "/net/#{url_escape net_service.name}"
rescue NetInfo::NotFoundError
  redirect '/'
end

patch '/api/log/:id/:num' do
  require_net_logger_role!

  @params = params.merge(JSON.parse(request.body.read))

  net_service = NetInfo.new(id: params[:id])
  net_service.update_log_entry!(num: params.fetch(:num).to_i, params:, user: @user)

  content_type 'application/json'
  return { success: true }.to_json
rescue NetInfo::NotAuthorizedError
  halt 401, 'not authorized'
end

delete '/api/log/:id/:num' do
  require_net_logger_role!

  net_service = NetInfo.new(id: params[:id])
  net_service.delete_log_entry!(num: params.fetch(:num).to_i, user: @user)

  content_type 'application/json'
  return { success: true }.to_json
rescue NetInfo::NotAuthorizedError
  halt 401, 'not authorized'
end

patch '/api/highlight/:id/:num' do
  require_net_logger_role!

  net_service = NetInfo.new(id: params[:id])
  requested_num = params.fetch(:num).to_i

  if net_service.current_highlight_num(user: @user) == requested_num
    highlight_num = 0
  else
    highlight_num = requested_num
  end

  net_service.highlight!(num: highlight_num, user: @user)

  content_type 'application/json'
  return { success: true }.to_json
rescue NetInfo::NotAuthorizedError
  halt 401, 'not authorized'
end

post '/close-net/:id' do
  require_net_logger_role!

  net_service = NetInfo.new(id: params[:id])
  halt 403, 'External nets are read-only.' unless net_service.net.local_net?
  net_service.close!(user: @user)

  @user.update!(
    monitoring_net: nil,
    monitoring_net_last_refreshed_at: nil,
    logging_net: nil,
    logging_password: nil,
  )

  redirect '/'
rescue NetInfo::NotAuthorizedError
  halt 401, 'not authorized'
rescue NetInfo::CouldNotCloseError => e
  halt 400, "there was an error closing this net: #{e.message}"
end

get '/closed-nets' do
  params[:days] ||= '1'

  scope = Tables::ClosedNet.left_outer_joins(:canonical_net).includes(:canonical_net)
  if params[:days] != 'all'
    start = params[:days].to_i.days.ago
    if start > Time.new(2000, 1, 1, 0, 0)
      scope = scope.where('started_at > ?', start)
    end
  end

  sort_name, sort_direction = params[:sort].to_s.split(' ', 2)
  sort_name = 'name' unless %w[name frequency band mode started_at].include?(sort_name)
  sort_direction = 'asc' unless %w[asc desc].include?(sort_direction)
  sort = {
    (sort_name == 'name' ? canonical_name_order_sql('closed_nets') : sort_name) => sort_direction
  }
  if sort_name == 'started_at'
    sort[canonical_name_order_sql('closed_nets')] = 'asc'
  else
    sort[:started_at] = 'asc'
  end
  params[:sort] = "#{sort_name} #{sort_direction}"
  scope = scope.order(sort)

  if params[:name].present?
    scope = scope.where('closed_nets.name like :name or frequency like :name', { name: "%#{params[:name].gsub(/%/, '\%')}%" })
  end

  @closed_nets = scope

  @total_days = ((Time.now - Tables::ClosedNet.order(:started_at).first.started_at) / 60 / 60 / 24).ceil
  @total_count = @closed_nets.count
  @closed_nets = @closed_nets.offset(params[:offset])
  @per_page = 100
  @more_pages = @total_count > @per_page
  @closed_nets = @closed_nets.limit(@per_page)
  @blocked_net_names = Tables::BlockedNet.pluck(:name)

  erb :closed_nets
end

get '/api/closed-nets' do
  content_type 'application/json'

  params[:days] ||= '1'

  scope = Tables::ClosedNet.left_outer_joins(:canonical_net).includes(:canonical_net)
  if params[:days] != 'all'
    start = params[:days].to_i.days.ago
    if start > Time.new(2000, 1, 1, 0, 0)
      scope = scope.where('started_at > ?', start)
    end
  end

  sort_name, sort_direction = params[:sort].to_s.split(' ', 2)
  sort_name = 'name' unless %w[name frequency band mode started_at].include?(sort_name)
  sort_direction = 'asc' unless %w[asc desc].include?(sort_direction)
  sort = {
    (sort_name == 'name' ? canonical_name_order_sql('closed_nets') : sort_name) => sort_direction
  }
  if sort_name == 'started_at'
    sort[canonical_name_order_sql('closed_nets')] = 'asc'
  else
    sort[:started_at] = 'asc'
  end
  scope = scope.order(sort)

  if params[:name].present?
    scope = scope.where('closed_nets.name like :name or frequency like :name', { name: "%#{params[:name].gsub(/%/, '\%')}%" })
  end

  total_count = scope.count
  per_page = 100
  scope = scope.offset(params[:offset]).limit(per_page)

  {
    closed_nets: scope,
    total_count:,
    per_page:,
  }.to_json
end

get '/closed-net/:id' do
  set_closed_net_details
  @page_title = @name
  erb :closed_net
rescue ActiveRecord::RecordNotFound
  status 404
  erb :missing_net
end

get '/api/closed-net/:id' do
  set_closed_net_details
  content_type 'application/json'
  {
    net: @closed_net.as_json(include: :club),
    canonicalNet: @canonical_net,
    checkinCount: @checkin_count,
    messageCount: @message_count,
    monitorCount: @monitor_count,
    netCount: @net_count,
    favoritedNet: @favorited_net,
    moreRecentClosedNet: @more_recent_closed_net,
    openNet: @open_net,
  }.to_json
rescue ActiveRecord::RecordNotFound
  status 404
  { error: 'not found' }.to_json
end

get '/groups' do
  @clubs = Tables::Club.order_by_name.pluck(:name, :full_name)

  erb :clubs
end

get '/api/groups' do
  content_type 'application/json'

  clubs = Tables::Club.order_by_name.to_a
  groups = clubs.map do |club|
    {
      id: club.id,
      name: club.name,
      full_name: club.full_name,
      website: club.about_url,
      description: club.description,
      logo_url: club.logo_url,
    }
  end

  groups.to_json
end

get '/api/group/:id' do
  content_type 'application/json'

  club = Tables::Club.find(params[:id])
  nets = club.canonical_nets.includes(:nets, :closed_nets).order(:canonical_name).filter_map do |canonical_net|
    records = canonical_net.nets.to_a + canonical_net.closed_nets.to_a
    next if records.empty?

    record = records.max_by { |net| [net.started_at || Time.at(0), net.id] }
    {
      id: record.id,
      name: canonical_net.canonical_name,
      band: record.band,
      mode: record.mode,
      frequency: record.frequency,
    }
  end

  {
    club: club.as_json.merge(
      slug: club.name,
      website: club.about_url,
    ),
    nets: nets,
  }.to_json
rescue ActiveRecord::RecordNotFound
  status 404
  { error: 'not found' }.to_json
end

get '/suggest-club' do
  if @user
    erb :suggest_club
  else
    erb "<p>Please <a href='/login'>log in</a> first.</p>"
  end
end

post '/suggest-club' do
  require_user!

  Tables::SuggestedClub.create!(
    name: params[:name],
    full_name: params[:full_name],
    website: params[:website],
    description: params[:description],
    nets: params[:nets],
    suggested_by: @user.call_sign
  )

  redirect '/groups?suggested=1'
end

post '/join-group/:id' do
  require_user!

  @club = Tables::Club.find(params[:id])
  @club.club_members.create!(user: @user)

  redirect "/group/#{url_escape @club.name}"
end

post '/leave-group/:id' do
  require_user!

  @club = Tables::Club.find(params[:id])
  @club.club_members.where(user_id: @user.id).delete_all

  if params[:return] == '/user'
    redirect '/user'
  else
    redirect "/group/#{url_escape @club.name}"
  end
end

get '/api/station_search/:query' do
  require_net_logger_role!

  content_type 'application/json'

  unless params[:club_id]
    status 400
    return { 'error' => 'must supply club_id' }.to_json
  end

  if params[:query].size < 2
    status 400
    return [].to_json
  end

  call_signs = Tables::ClubStation
    .joins(:station)
    .where(club_id: params[:club_id])
    .where('club_stations.call_sign like :query or club_stations.preferred_name like :query or stations.first_name like :query or stations.last_name like :query', query: "%#{params[:query]}%")
    .order(updated_at: :desc)
    .limit(15)
    .pluck(:call_sign)
  Tables::Station.where(call_sign: call_signs).to_json
end

get '/api/station/:call_sign' do
  require_net_logger_role!

  content_type 'application/json'

  begin
    station = StationUpdater.new(params[:call_sign]).call
  rescue StationUpdater::NotFound => e
    status 404
    return { 'error' => e.message }.to_json
  rescue Qrz::Error => e
    status 500
    return { 'error' => e.message }.to_json
  end

  attributes = station.attributes

  if (club_station = params[:club_id] && Tables::ClubStation.where(club_id: params[:club_id], call_sign: params[:call_sign]).first)
    attributes.merge!(club_station.attributes.slice('preferred_name', 'notes'))
  end

  if params[:net_name].present?
    net_station = Tables::NetStation.find_by(net_name: params[:net_name], call_sign: params[:call_sign])
    net_checkins = net_station&.check_in_count || 0
    net_last_check_in = net_station&.last_check_in

    club_checkins = 0
    club_last_check_in = nil
    if params[:club_id].present?
      club_station = Tables::ClubStation.find_by(club_id: params[:club_id], call_sign: params[:call_sign])
      club_checkins = club_station&.check_in_count || 0
      club_last_check_in = club_station&.last_check_in
    end

    attributes[:net_checkins] = net_checkins
    attributes[:net_last_check_in] = net_last_check_in
    attributes[:club_checkins] = club_checkins
    attributes[:club_last_check_in] = club_last_check_in
  end

  attributes.to_json
end

get '/station/:call_sign/image' do
  require_user!

  expires Tables::Station::EXPIRATION_IN_SECONDS, :public, :must_revalidate

  begin
    station = StationUpdater.new(params[:call_sign]).call
  rescue StationUpdater::NotFound
    content_type 'image/png'
    return ONE_PIXEL_IMAGE
  rescue Qrz::Error => e
    status 500
    return erb("qrz error: #{e.message}")
  end

  image_url = station.image.presence

  unless image_url
    content_type 'image/png'
    return ONE_PIXEL_IMAGE
  end

  redirect image_url
end

post '/favorite' do
  require_user!

  if @user.favorites.count >= MAX_FAVORITES
    status 400
    erb "<p><em>You cannot have more than #{MAX_FAVORITES} favorites.</em></p>"
  end

  begin
    station = QrzAutoSession.new.lookup(params[:call_sign])
  rescue Qrz::Error
  end

  @user.favorites.create!(
    call_sign: station ? station[:call_sign] : params[:call_sign].upcase,
    first_name: station && station[:first_name],
    last_name: station && station[:last_name],
  )

  redirect '/favorites'
rescue ActiveRecord::RecordNotUnique
  redirect '/favorites'
end

post '/api/favorite/:call_sign' do
  content_type 'application/json'
  require_user!

  if @user.favorites.count >= MAX_FAVORITES
    return {
      error: "ERROR: You cannot have more than #{MAX_FAVORITES} favorites."
    }.to_json
  end

  begin
    station = QrzAutoSession.new.lookup(params[:call_sign])
  rescue Qrz::Error
  end

  fave = @user.favorites.create!(
    call_sign: station ? station[:call_sign] : params[:call_sign].upcase,
    first_name: station && station[:first_name],
    last_name: station && station[:last_name],
  )

  { favorited: true }.to_json
end

post '/api/unfavorite/:call_sign' do
  content_type 'application/json'
  require_user!

  cs_upper = params[:call_sign].upcase
  @user.favorites.where(call_sign: cs_upper).delete_all

  { favorited: false }.to_json
end

post '/api/favorite_net/:canonical_net_id' do
  content_type 'application/json'
  require_user!

  if @user.favorite_nets.count >= MAX_FAVORITES
    return {
      error: "ERROR: You cannot have more than #{MAX_FAVORITES} favorites."
    }.to_json
  end

  canonical_net = Tables::CanonicalNet.find_by(id: params[:canonical_net_id]) || CanonicalNetResolver.resolve(params[:canonical_net_id].tr('+', ' '))
  halt 404, { error: 'net not found' }.to_json unless canonical_net

  @user.favorite_nets.create!(canonical_net:)

  { favorited: true }.to_json
end

post '/api/unfavorite_net/:canonical_net_id' do
  content_type 'application/json'
  require_user!

  canonical_net = Tables::CanonicalNet.find_by(id: params[:canonical_net_id]) || CanonicalNetResolver.resolve(params[:canonical_net_id].tr('+', ' '))
  halt 404, { error: 'net not found' }.to_json unless canonical_net

  @user.favorite_nets.where(canonical_net_id: canonical_net.id).delete_all

  { favorited: false }.to_json
end

get '/user' do
  require_user!

  @my_clubs = @user.clubs.order_by_name
  @blocked_stations = @user.blocked_stations.order(:call_sign)
  @api_tokens = @user.api_tokens.order(last_used_at: :desc, created_at: :desc)

  @page_title = 'User Profile and Settings'
  erb :user
end

delete '/user/api_tokens/:id' do
  require_user!

  api_token = @user.api_tokens.find_by(id: params[:id])
  halt 404, 'not found' unless api_token

  api_token.destroy!
  redirect '/user'
end

get '/user/delete' do
  require_user!

  @page_title = 'Delete Account'
  erb :delete_user
end

post '/user/delete' do
  require_user!

  call_signs = @user.favorites.distinct.pluck(:call_sign)
  @user.destroy!
  session.clear

  redirect '/'
end

get '/favorites' do
  require_user!
  set_favorites
  @page_title = 'Favorites'
  erb :favorites
end

get '/api/favorites' do
  require_user!
  content_type 'application/json'
  set_favorites
  {
    favorites: @favorite_details,
    favorite_nets: @favorite_net_details
  }.to_json
end

get '/api/blocked-stations' do
  require_user!
  content_type 'application/json'

  {
    blocked_stations: @user.blocked_stations.order(:call_sign).map { |blocked_station|
      {
        id: blocked_station.id,
        call_sign: blocked_station.call_sign
      }
    }
  }.to_json
end

post '/api/blocked-stations/:call_sign' do
  require_user!
  content_type 'application/json'

  call_sign = params[:call_sign].to_s.strip.upcase
  halt 400, { error: 'call_sign required' }.to_json if call_sign.empty?

  @user.blocked_stations.find_or_create_by!(call_sign: call_sign)

  { blocked: true }.to_json
end

delete '/api/blocked-stations/:call_sign' do
  require_user!
  content_type 'application/json'

  call_sign = params[:call_sign].to_s.strip.upcase
  halt 400, { error: 'call_sign required' }.to_json if call_sign.empty?

  @user.blocked_stations.where(call_sign: call_sign).delete_all

  { blocked: false }.to_json
end

post '/api/feedback' do
  require_user!
  content_type 'application/json'

  begin
    body = JSON.parse(request.body.read)
  rescue JSON::ParserError
    status 400
    return { error: 'invalid JSON' }.to_json
  end

  type = body['type'].to_s.strip.downcase
  title = body['title'].to_s.strip
  description = body['description'].to_s.strip

  unless %w[feature bug].include?(type)
    status 400
    return { error: 'type must be feature or bug' }.to_json
  end

  if title.length < 3 || title.length > 120
    status 400
    return { error: 'title must be between 3 and 120 characters' }.to_json
  end

  if description.length < 10 || description.length > 5000
    status 400
    return { error: 'description must be between 10 and 5000 characters' }.to_json
  end

  begin
    firestore = firestore_client
    unless firestore
      status 503
      return { error: 'feedback service unavailable' }.to_json
    end

    now = firestore.field_server_time
    doc = firestore.col('feedback_items').add(
      type:,
      title:,
      description:,
      status: 'new',
      source: 'mobile_app',
      reporterUserId: @user.id,
      reporterCallSign: @user.call_sign,
      appVersion: body['appVersion'].to_s.strip.presence,
      platform: body['platform'].to_s.strip.presence,
      createdAt: now,
      updatedAt: now,
    )

    { ok: true, id: doc.document_id }.to_json
  end
end

post '/preferences' do
  require_user!

  @user.time_format = params[:time_format]
  @user.theme = params[:theme]
  @user.save!

  redirect '/'
end

post '/blocked-stations' do
  require_user!

  call_sign = params[:call_sign].to_s.strip.upcase
  @user.blocked_stations.create!(call_sign: call_sign)

  redirect '/user'
end

delete '/blocked-stations/:id' do
  require_user!

  blocked_station = @user.blocked_stations.find(params[:id])
  blocked_station.destroy!

  redirect '/user'
end

post '/api/net/:id/blocked-stations/:call_sign' do
  require_net_logger_role!

  net_service = NetInfo.new(id: params[:id])
  net_service.block_station!(call_sign: params[:call_sign], user: @user)

  content_type 'application/json'
  { blocked: true }.to_json
end

get '/login' do
  @page_title = 'Log in'
  erb :login
end

post '/login' do
  params[:net] = CGI.unescape(params[:net]) if params[:net]
  now = Time.now

  if APPLE_REVIEW_DEMO_ENABLED && params[:call_sign].to_s.strip.upcase == APPLE_REVIEW_DEMO_CALL_SIGN
    raise Qrz::Error, 'wrong password' unless params[:password] == APPLE_REVIEW_DEMO_PASSWORD

    @user = Tables::User.find_by(call_sign: APPLE_REVIEW_DEMO_CALL_SIGN)
    raise Qrz::Error, 'user not found' unless @user

    @user.update!(last_signed_in_at: now, last_web_active_at: now)
    qrz_session = nil
  else
    qrz = Qrz.login(
      username: params[:call_sign],
      password: params[:password],
    )
    result = qrz.lookup(params[:call_sign])

    @user = Tables::User.find_or_initialize_by(call_sign: result[:call_sign])
    @user.last_signed_in_at = now
    @user.last_web_active_at = now
    @user.update!(result.slice(:call_sign, :first_name, :last_name, :image))
    qrz_session = qrz.session
  end

  session.clear
  session[:user_id] = @user.id
  session[:qrz_session] = qrz_session

  redirect params[:net] ? "/net/#{url_escape params[:net]}" : '/'
rescue Qrz::Error => e
  status 400

  if request.accept.include?('application/json')
    content_type 'application/json'
    { error: e.message }.to_json
  else
    @error = e.message
    erb :login
  end
end

get '/logout' do
  erb :logout
end

post '/logout' do
  session.clear
  redirect '/'
end

post '/api/auth/login' do
  content_type 'application/json'

  begin
    body = JSON.parse(request.body.read)
  rescue JSON::ParserError
    status 400
    return { error: 'invalid JSON' }.to_json
  end

  call_sign = body['call_sign'].to_s.strip
  password = body['password'].to_s
  platform = body['platform'].to_s.strip
  now = Time.now

  if call_sign.empty? || password.empty? || platform.empty?
    status 400
    return { error: 'call_sign, password, and platform are required' }.to_json
  end

  if APPLE_REVIEW_DEMO_ENABLED && call_sign.upcase == APPLE_REVIEW_DEMO_CALL_SIGN
    if password == APPLE_REVIEW_DEMO_PASSWORD
      user = Tables::User.find_by(call_sign: APPLE_REVIEW_DEMO_CALL_SIGN)
      unless user
        status 401
        return { error: 'user not found' }.to_json
      end
      user.update!(last_signed_in_at: now, last_mobile_active_at: now)
      api_token = Tables::ApiToken.generate_for(user, platform:)
      return { token: api_token.raw_token, user: user }.to_json
    else
      return { error: "wrong password" }.to_json
    end
  end

  begin
    qrz = Qrz.login(username: call_sign, password: password)
    result = qrz.lookup(call_sign)
  rescue Qrz::Error => e
    status 401
    return { error: e.message }.to_json
  end

  user = Tables::User.find_or_initialize_by(call_sign: result[:call_sign])
  user.last_signed_in_at = now
  user.last_mobile_active_at = now
  user.update!(result.slice(:call_sign, :first_name, :last_name, :image))

  api_token = Tables::ApiToken.generate_for(user, platform:)

  { token: api_token.raw_token, user: user }.to_json
end

delete '/api/auth/logout' do
  content_type 'application/json'

  token = request.env['HTTP_AUTHORIZATION']&.sub(/\ABearer\s+/i, '')
  unless token
    status 401
    return { error: 'not authenticated' }.to_json
  end

  api_token = Tables::ApiToken.find_by_raw_token(token)
  unless api_token
    status 401
    return { error: 'not authenticated' }.to_json
  end

  api_token.destroy!
  { success: true }.to_json
end

def net_centers(nets)
  nets.map do |net|
    next unless net.show_circle?
    {
      latitude: net.center_latitude,
      longitude: net.center_longitude,
      radius: net.center_radius,
      id: net.id,
      name: net.name,
      url: "/net/#{url_escape(net.name)}",
    }
  end.compact.sort_by { |c| c[:radius] }.reverse
end

def gather_weekly_stats
  Time.zone = 'America/Chicago'

  time_range = 1.year.ago..Time.zone.now
  weeks = weeks_in_range(time_range).to_a

  new_user_values = stat_values_by_week(weeks, 'new_users_per_week')
  web_active_user_values = stat_values_by_week(weeks, ['active_web_users_per_week', 'active_users_per_week'])
  mobile_active_user_values = stat_values_by_week(weeks, 'active_mobile_users_per_week')
  @user_stats_weekly = {
    new_users: {
      x: weeks,
      y: new_user_values,
      name: 'new',
      type: 'bar'
    },
    web_active_users: {
      x: weeks,
      y: web_active_user_values,
      name: 'web active',
      type: 'bar'
    },
    mobile_active_users: {
      x: weeks,
      y: mobile_active_user_values,
      name: 'mobile active',
      type: 'bar'
    }
  }
end

get '/admin' do
  require_admin!

  @page_title = 'Admin'

  gather_weekly_stats

  active_nets = Tables::Net.where(host: 'ragchew.site')
                           .where('created_at >= ?', 7.days.ago)
                           .includes(:club)
  closed_nets = Tables::ClosedNet.where(host: 'ragchew.site')
                                 .where('created_at >= ?', 7.days.ago)
                                 .includes(:club)
  @ragchew_nets = (active_nets.to_a + closed_nets.to_a).sort_by(&:created_at).reverse
  @new_users = Tables::User.where('created_at >= ?', 7.days.ago)
                           .order(created_at: :desc)
  @user_count_last_30_days = active_user_count('last_web_active_at', since: 30.days.ago)
  @suggested_clubs = Tables::SuggestedClub.order(created_at: :desc)
  @suggested_canonical_net_merge_count = CanonicalNetResolver.suggestion_count

  @recent_reactions = Tables::ClosedNet.where('started_at >= ?', 7.days.ago).sum(:message_reaction_count)
  @review_user = ReviewDemo.user
  @review_net = ReviewDemo.net

  erb :admin
end

get '/admin/users' do
  require_admin!

  @page_title = 'Admin - Users'

  @per_page = 100

  order = case params[:order]
          when 'call_sign'
            { call_sign: :asc }
          when 'first_name,last_name'
            { first_name: :asc, last_name: :asc }
          when 'created_at'
            { created_at: :desc }
          when 'last_signed_in_at'
            { last_signed_in_at: :desc }
          when 'last_mobile_active_at'
            { last_mobile_active_at: :desc }
          when 'last_web_active_at', nil
            { last_web_active_at: :desc }
          end
  scope = Tables::User.order(order)
  scope = scope.where('call_sign like ?', '%' + params[:call_sign] + '%') if params[:call_sign]
  scope = scope.offset(params[:offset]) if params[:offset]
  @more_pages = scope.count > @per_page
  scope = scope.limit(@per_page)
  @users = scope.to_a
  @user_count_total = Tables::User.count
  @web_user_count_last_30_days = active_user_count('last_web_active_at', since: 30.days.ago)
  @web_user_count_last_7_days = active_user_count('last_web_active_at', since: 7.days.ago)
  @web_user_count_last_24_hours = active_user_count('last_web_active_at', since: 24.hours.ago)
  @web_user_count_last_1_hour = active_user_count('last_web_active_at', since: 1.hour.ago)
  @mobile_user_count_last_30_days = active_user_count('last_mobile_active_at', since: 30.days.ago)
  @mobile_user_count_last_7_days = active_user_count('last_mobile_active_at', since: 7.days.ago)
  @mobile_user_count_last_24_hours = active_user_count('last_mobile_active_at', since: 24.hours.ago)
  @mobile_user_count_last_1_hour = active_user_count('last_mobile_active_at', since: 1.hour.ago)

  erb :admin_users
end

get '/admin/users/:id' do
  require_admin!

  unless params[:id].match?(/^\d+$/)
    # It's a callsign, find the user and redirect
    if (user = Tables::User.find_by(call_sign: params[:id].upcase))
      redirect "/admin/users/#{user.id}"
    else
      status 404
      return "User not found"
    end
  end

  @page_title = 'Admin - User'
  @user_to_edit = Tables::User.find(params[:id])
  @club_members = @user_to_edit.club_members.includes(:club).order('clubs.name').to_a
  erb :admin_user
end

post '/admin/users/:id' do
  require_admin!

  @user_to_edit = Tables::User.find(params[:id])
  @user_to_edit.admin = params[:admin] == 'true'
  @user_to_edit.net_logger = params[:net_logger] == 'true'
  @user_to_edit.net_creation_blocked = params[:net_creation_blocked] == 'true'
  @user_to_edit.test_user = params[:test_user] == 'true'
  @user_to_edit.save!

  redirect "/admin/users/#{params[:id]}"
end

post '/admin/users/:id/clubs' do
  require_admin!

  @user_to_edit = Tables::User.find(params[:id])
  @club = Tables::Club.find(params[:club_id])

  # Check if user is already a member
  existing_membership = @club.club_members.find_by(user_id: @user_to_edit.id)
  if existing_membership
    # User is already a member, just redirect back
    redirect "/admin/users/#{@user_to_edit.id}#clubs"
  else
    @club.club_members.create!(user: @user_to_edit)
    redirect "/admin/users/#{@user_to_edit.id}#clubs"
  end
rescue ActiveRecord::RecordNotFound
  status 404
  return { error: 'Club or user not found.' }.to_json
end

delete '/admin/users/:id/clubs/:club_id' do
  require_admin!

  @user_to_edit = Tables::User.find(params[:id])
  @club = Tables::Club.find(params[:club_id])
  @member = @club.club_members.find_by!(user_id: @user_to_edit.id)
  @member.destroy

  redirect "/admin/users/#{@user_to_edit.id}#clubs"
rescue ActiveRecord::RecordNotFound
  status 404
  return { error: 'Membership not found.' }.to_json
end

get '/api/admin/users/:id/qrz' do
  require_admin!

  @user_to_edit = Tables::User.find(params[:id])

  content_type 'application/json'
  begin
    station = QrzAutoSession.new.lookup(@user_to_edit.call_sign)

    # Add calculated lat/lon coordinates if grid square is available
    if station[:grid_square]
      lat, lon = GridSquare.new(station[:grid_square]).to_a
      if lat && lon
        station[:latitude] = lat
        station[:longitude] = lon
      end
    end

    station.to_json
  rescue Qrz::NotFound
    status 404
    return { error: 'Call sign not found in QRZ database.' }.to_json
  rescue Qrz::Error => e
    status 500
    return { error: "QRZ lookup failed: #{e.message}" }.to_json
  rescue => e
    status 500
    return { error: "Unexpected error: #{e.message}" }.to_json
  end
end

get '/admin/closed-nets' do
  require_admin!

  per_page = 20
  scope = Tables::ClosedNet.order(started_at: :desc)
  scope = scope.where('name like ?', '%' + params[:name] + '%') if params[:name]
  @total_count = scope.count
  scope = scope.where('started_at < ?', params[:started_at]) if params[:started_at]
  @more_pages = scope.count - per_page > 0
  @closed_nets = scope.limit(per_page)

  erb :admin_closed_nets
end

delete '/admin/closed-net/:id' do
  require_admin!

  Tables::ClosedNet.where(id: params[:id]).delete_all

  redirect '/admin/closed-nets'
end

get '/admin/clubs' do
  require_admin!

  scope = Tables::Club.order(:name)
  scope = scope.where(
    'name like :query or full_name like :query',
    query: '%' + params[:name] + '%'
  ) if params[:name]
  @clubs = scope.to_a

  erb :admin_clubs
end

get '/api/admin/clubs/search' do
  require_admin!

  content_type 'application/json'

  query = params[:q].to_s.strip
  if query.length < 2
    return [].to_json
  end

  clubs = Tables::Club.where(
    'name like :query or full_name like :query',
    query: '%' + query + '%'
  ).order(:name).limit(10).select(:id, :name, :full_name)

  clubs.to_json
end

get '/admin/clubs/new' do
  require_admin!

  @club = Tables::Club.new

  if params[:suggested_club_id]
    suggested_club = Tables::SuggestedClub.find(params[:suggested_club_id])
    @club.name = suggested_club.name
    @club.full_name = suggested_club.full_name
    @club.about_url = suggested_club.website
    @club.description = suggested_club.description
    @club.net_patterns = suggested_club.nets.present? ? [suggested_club.nets] : nil
  end

  @url = "/admin/clubs"

  erb :admin_club_edit
end

get '/admin/clubs/:id/edit' do
  require_admin!

  @club = Tables::Club.find(params[:id])
  @club_members = @club.club_members.includes(:user).order('users.call_sign').to_a

  @url = "/admin/clubs/#{@club.id}"

  erb :admin_club_edit
end

post '/admin/clubs' do
  require_admin!

  @club = Tables::Club.create!(name: params[:club][:name])
  fix_club_params(params)
  @club.update!(params[:club])

  only_blank = params[:force_update_existing_nets] != 'true'
  AssociateClubWithNets.new(@club, only_blank:).call
  AssociateNetWithClub.clear_clubs_cache

  redirect "/admin/clubs/#{@club.id}/edit"
rescue JSON::ParserError
  status 400
  'error parsing JSON'
rescue ActiveRecord::RecordInvalid => e
  status 400
  e.message
end

patch '/admin/clubs/:id' do
  require_admin!

  @club = Tables::Club.find(params[:id])
  fix_club_params(params)
  @club.update!(params[:club])

  only_blank = params[:force_update_existing_nets] != 'true'
  AssociateClubWithNets.new(@club, only_blank:).call
  AssociateNetWithClub.clear_clubs_cache

  redirect "/admin/clubs/#{@club.id}/edit"
rescue JSON::ParserError
  status 400
  'error parsing JSON'
end

delete '/admin/clubs/:id' do
  require_admin!

  @club = Tables::Club.find(params[:id])
  @club.destroy

  redirect '/admin/clubs'
end

post '/admin/clubs/:id/members' do
  require_admin!

  @club = Tables::Club.find(params[:id])
  user_to_add = Tables::User.find_by!(call_sign: params[:call_sign])
  @club.club_members.create!(user: user_to_add)

  redirect "/admin/clubs/#{@club.id}/edit#members"
rescue ActiveRecord::RecordNotFound
  status 404
  'user not found'
end

delete '/admin/clubs/:id/members/:user_id' do
  require_admin!

  @club = Tables::Club.find(params[:id])
  @member = @club.club_members.find_by!(user_id: params[:user_id])
  @member.destroy

  redirect "/admin/clubs/#{@club.id}/edit#members"
rescue ActiveRecord::RecordNotFound
  status 404
  'user not found'
end

post '/admin/clubs/:id/canonical-nets' do
  require_admin!

  @club = Tables::Club.find(params[:id])
  canonical_net = Tables::CanonicalNet.find(params[:canonical_net_id])
  canonical_net.update!(club: @club)

  redirect "/admin/clubs/#{@club.id}/edit"
rescue ActiveRecord::RecordNotFound
  status 404
  'canonical net not found'
end

get '/admin/nets' do
  require_admin!

  @nets = Tables::Net.includes(:club, :canonical_net).order(:name).to_a
  @clubs = Tables::Club.order(:name).to_a

  erb :admin_nets
end

get '/admin/canonical-nets' do
  require_admin!

  @page_title = 'Canonical Nets'
  @review = params[:view] == 'suggestions'
  @directory = params[:view] == 'directory' || params.key?(:name) || params.key?(:offset)
  @offset = [params[:offset].to_i, 0].max
  if @review
    @suggested_canonical_net_groups = CanonicalNetResolver.suggestions
    @ignored_canonical_net_suggestion_count = Tables::IgnoredCanonicalNetSuggestion.count
  elsif @directory
    scope = Tables::CanonicalNet.order(:canonical_name)
    if params[:name].present?
      terms = params[:name].split('|').map(&:strip).reject(&:empty?).uniq
      like_terms = terms.map { |term| "%#{term.gsub(/[\\%_]/) { |char| "\\#{char}" }}%" }
      if like_terms.any?
        conditions = Array.new(like_terms.size, 'canonical_name like ?').join(' OR ')
        scope = scope.where(conditions, *like_terms)
      end
    end

    @canonical_nets_total_count = scope.count
    @canonical_nets_per_page = 100
    @canonical_nets = scope.offset(@offset).limit(@canonical_nets_per_page).to_a
    @canonical_nets_more_pages = (@canonical_nets_total_count - @offset) > @canonical_nets_per_page
    ids = @canonical_nets.map(&:id)
    @active_counts, @closed_counts, @favorite_counts = [Tables::Net, Tables::ClosedNet, Tables::FavoriteNet].map do |model|
      model.where(canonical_net_id: ids).group(:canonical_net_id).count
    end
  else
    @event_kind = %w[manual automatic].include?(params[:kind]) ? params[:kind] : 'all'
    events = Tables::CanonicalNetEvent.order(created_at: :desc, id: :desc)
    events = events.where(kind: @event_kind) unless @event_kind == 'all'
    if params[:before].present? && (cursor = events.find_by(id: params[:before].to_i))
      events = events.where('(created_at, id) < (?, ?)', cursor.created_at, cursor.id)
    end
    @events = events.includes(:canonical_net).limit(21).to_a
    @more_events = @events.pop if @events.size > 20
    @event_counts = Tables::CanonicalNetEvent.where('created_at >= ?', 30.days.ago).group(:kind).count
  end

  erb :admin_canonical_nets
end

post '/admin/canonical-nets/rebuild-suggestions' do
  require_admin!

  CanonicalNetResolver.rebuild_cached_suggestions!
  redirect '/admin/canonical-nets?view=suggestions'
end

get '/admin/ignored-canonical-net-suggestions' do
  require_admin!

  @ignored_canonical_net_suggestions = Tables::IgnoredCanonicalNetSuggestion.order(created_at: :desc).to_a
  erb :admin_ignored_canonical_net_suggestions
end

get '/admin/canonical-nets/:id' do
  require_admin!

  @canonical_net = Tables::CanonicalNet.find(params[:id])
  @alias_details = @canonical_net.alias_details
  erb :admin_canonical_net
end

get '/api/admin/canonical-nets/search' do
  require_admin!
  content_type 'application/json'

  query = params[:q].to_s.strip
  return [].to_json if query.length < 2

  scope = Tables::CanonicalNet.order(:canonical_name)
  scope = scope.where.not(id: params[:exclude_id].to_i) if params[:exclude_id].present?
  exclude_ids = Array(params[:exclude_ids].to_s.split(',')).map(&:to_i).select(&:positive?).uniq
  scope = scope.where.not(id: exclude_ids) if exclude_ids.any?
  like = "%#{query.gsub(/[\\%_]/) { |char| "\\#{char}" }}%"

  results = scope.where('canonical_name like ?', like)
                 .includes(:nets, :closed_nets)
                 .limit(10)
                 .map do |canonical_net|
    {
      id: canonical_net.id,
      canonical_name: canonical_net.canonical_name,
      aliases: canonical_net.all_names - [canonical_net.canonical_name],
      active_count: canonical_net.nets.count,
      closed_count: canonical_net.closed_nets.count,
    }
  end

  results.to_json
end

post '/admin/canonical-nets/merge' do
  require_admin!

  canonical_net_ids = Array(params[:canonical_net_ids]).map(&:to_i).uniq
  desired_name = params[:canonical_name].to_s.strip
  existing_target = desired_name.present? ? Tables::CanonicalNet.find_by(canonical_name: desired_name) : nil
  canonical_net_ids |= [existing_target.id] if existing_target
  halt 400, 'select at least two canonical net names' if canonical_net_ids.size < 2

  canonical_nets = Tables::CanonicalNet.where(id: canonical_net_ids).order(:id).to_a
  halt 404, 'canonical net not found' if canonical_nets.size != canonical_net_ids.size

  target = if desired_name.present?
             existing_target || canonical_nets.find { |canonical_net| canonical_net.canonical_name == desired_name } || canonical_nets.first
           else
             canonical_nets.first
           end
  other_groups = canonical_nets.reject { |canonical_net| canonical_net.id == target.id }

  target.merge!(other_groups:, canonical_name: desired_name, actor: @user.call_sign)

  redirect "/admin/canonical-nets?name=#{url_escape(target.canonical_name)}"
end

patch '/admin/canonical-nets/:id' do
  require_admin!

  canonical_net = Tables::CanonicalNet.find(params[:id])
  canonical_net.update!(canonical_name: params[:canonical_name])
  canonical_net.favorite_nets.update_all(net_name: canonical_net.canonical_name)

  redirect "/admin/canonical-nets?name=#{url_escape(canonical_net.canonical_name)}"
end

post '/admin/canonical-nets/:id/remove-alias' do
  require_admin!

  canonical_net = Tables::CanonicalNet.find(params[:id])
  canonical_net.split_out_alias!(alias_name: params[:alias_name])

  redirect "/admin/canonical-nets/#{canonical_net.id}"
rescue ArgumentError => e
  status 400
  e.message
end

delete '/admin/canonical-nets/:id' do
  require_admin!

  canonical_net = Tables::CanonicalNet.find(params[:id])
  canonical_net.destroy_with_splits!

  redirect '/admin/canonical-nets'
rescue ArgumentError => e
  status 400
  e.message
end

post '/admin/canonical-net-suggestions/ignore' do
  require_admin!

  signature = params[:signature].to_s.strip
  halt 400, 'missing signature' if signature.empty?

  Tables::IgnoredCanonicalNetSuggestion.find_or_create_by!(signature:) do |ignored|
    ignored.summary = params[:summary].to_s.strip.presence
  end
  Tables::SuggestedCanonicalNetMerge.where(signature:).delete_all

  redirect '/admin/canonical-nets?view=suggestions'
end

delete '/admin/canonical-net-suggestions/:id' do
  require_admin!

  Tables::IgnoredCanonicalNetSuggestion.find(params[:id]).destroy!
  redirect '/admin/canonical-nets?view=suggestions'
end

get '/admin/nets/:id' do
  require_admin!

  net = Tables::Net.find(params[:id])
  redirect "/net/#{url_escape net.name}"
end

delete '/admin/nets/:id' do
  require_admin!

  Tables::Net.find(params[:id]).destroy

  redirect '/admin/nets'
end

post '/admin/refresh-net-list' do
  require_admin!

  NetList.new.list

  redirect '/admin/nets'
end

post '/admin/batch-edit-nets' do
  require_admin!

  nets = Tables::Net.where(id: params[:net_ids])
  case params[:action]
  when 'associate club'
    if params[:club_id].blank?
      nets.update_all(club_id: nil)
    else
      club = Tables::Club.find(params[:club_id])
      nets.update_all(club_id: club.id)
    end
  when 'delete nets'
    nets.delete_all
  else
    raise "unexpected batch action: #{params[:action]}"
  end

  redirect '/admin/nets'
end

post '/admin/associate-clubs' do
  require_admin!

  Tables::Club.find_each do |club|
    AssociateClubWithNets.new(
      club,
      only_blank: true,
      created_seconds_ago: 60 * 60,
    ).call
  end

  redirect '/admin/nets'
end

get '/admin/table/:table' do
  require_admin!

  per_page = 100
  klass = admin_table_klass(params[:table])
  scope = klass.order(:id)
  scope = scope.where('id > ?', params[:after]) if params[:after]
  if params[:column].present? && params[:value].present?
    column = ActiveRecord::Base.connection.quote_column_name(params[:column])
    value = params[:value]
    operator = params[:operator].presence || '='

    allowed_operators = %w[= < <= > >= LIKE]
    operator = '=' unless allowed_operators.include?(operator)

    # Handle boolean columns
    column_info = klass.columns.find { |c| c.name == params[:column] }
    if column_info&.type == :boolean
      value = value.to_s.downcase == 'true'
    end

    if operator == 'LIKE'
      value = "%#{value}%" unless value.to_s.include?('%')
    end

    scope = scope.where("#{column} #{operator} ?", value)
  end
  @count = scope.count
  @more_pages = @count > per_page
  scope.limit!(per_page)
  @records = scope.to_a
  @columns = klass.columns

  erb :admin_table
end

get '/admin/table/:table/:id/edit' do
  require_admin!

  @klass = admin_table_klass(params[:table])
  @record = @klass.find(params[:id])
  @columns = @klass.columns
  @return_to = params[:return_to].presence || "/admin/table/#{params[:table]}"
  @form_values = @record.attributes.transform_values { |value| value.nil? ? '' : value.to_s }

  erb :admin_table_edit
end

patch '/admin/table/:table/:id' do
  require_admin!

  @klass = admin_table_klass(params[:table])
  @record = @klass.find(params[:id])
  @columns = @klass.columns
  @return_to = params[:return_to].presence || "/admin/table/#{params[:table]}/#{@record.id}/edit"
  @form_values = params.fetch('record', {}).to_h

  begin
    @record.assign_attributes(admin_table_attributes_from_params(@klass, @form_values))
    @record.save!
    redirect @return_to
  rescue ActiveRecord::ActiveRecordError => e
    @error_message = e.message
    status 422
    erb :admin_table_edit
  end
end

delete '/admin/table/:table/:id' do
  require_admin!

  klass = admin_table_klass(params[:table])
  record = klass.find(params[:id])
  record.destroy!

  redirect params[:return_to].presence || "/admin/table/#{params[:table]}"
end

get '/admin/suggested-clubs' do
  require_admin!

  @suggested_clubs = Tables::SuggestedClub.order(created_at: :desc)

  erb :admin_suggested_clubs
end

delete '/admin/suggested-clubs/:id' do
  require_admin!

  Tables::SuggestedClub.find(params[:id]).destroy

  redirect '/admin/suggested-clubs'
end

post '/api/user/add_device' do
  content_type 'application/json'

  require_user!

  data = JSON.parse(request.body.read)
  @user.devices.find_or_create_by!(data.slice('token', 'platform', 'data'))

  { ok: true }.to_json
end

post '/api/user/remove_device' do
  content_type 'application/json'

  require_user!

  data = JSON.parse(request.body.read)
  @user.devices.where(token: data['token']).limit(1).delete_all

  { ok: true }.to_json
end

patch '/api/user/device_preferences' do
  content_type 'application/json'

  require_user!

  begin
    data = JSON.parse(request.body.read)
  rescue JSON::ParserError
    status 400
    return { error: 'invalid JSON' }.to_json
  end

  token = data['token'].to_s
  if token.empty?
    status 400
    return { error: 'token is required' }.to_json
  end

  device = @user.devices.find_by(token:)
  unless device
    status 404
    return { error: 'device not found' }.to_json
  end

  attributes = {}

  if data.key?('awake_hours')
    awake_hours = data['awake_hours']
    if awake_hours.nil?
      attributes[:awake_start_utc_minute] = nil
      attributes[:awake_end_utc_minute] = nil
    elsif awake_hours.is_a?(Hash)
      start_utc = awake_hours['start_utc']
      end_utc = awake_hours['end_utc']

      if start_utc.nil? || end_utc.nil?
        status 400
        return { error: 'awake_hours must include start_utc and end_utc' }.to_json
      end

      start_minute = Tables::Device.parse_utc_time(start_utc)
      end_minute = Tables::Device.parse_utc_time(end_utc)
      unless start_minute && end_minute
        status 400
        return { error: 'awake hours must use HH:MM format in UTC' }.to_json
      end

      attributes[:awake_start_utc_minute] = start_minute
      attributes[:awake_end_utc_minute] = end_minute
    else
      status 400
      return { error: 'awake_hours must be an object or null' }.to_json
    end
  end

  {
    'favorite_station_notifications' => :favorite_station_notifications,
    'favorite_net_notifications' => :favorite_net_notifications
  }.each do |key, attribute|
    next unless data.key?(key)

    value = data[key]
    unless value == true || value == false
      status 400
      return { error: "#{key} must be true or false" }.to_json
    end

    attributes[attribute] = value
  end

  begin
    device.update!(attributes)
  rescue ActiveRecord::RecordInvalid => e
    status 400
    return { error: e.record.errors.full_messages.first }.to_json
  end

  { ok: true, preferences: device.notification_preferences_as_json }.to_json
end

post '/api/monitor/:net_id' do
  content_type 'application/json'

  require_user!

  @net_info = NetInfo.new(id: params[:net_id])
  @net = @net_info.net

  @net_info.monitor!(user: @user)

  { ok: true }.to_json
rescue NetInfo::NotAuthorizedError
  status 401
  { error: 'not authorized' }.to_json
rescue NetInfo::NotFoundError
  status 404
  { error: true }.to_json
rescue NetInfo::ServerError => error
  status 502
  { error: error.message }.to_json
end

post '/api/unmonitor/:net_id' do
  content_type 'application/json'

  require_user!

  if @user.monitoring_net && @user.monitoring_net == @user.logging_net
    status 400
    return 'you cannot stop monitoring a net you are logging'
  end

  @net_info = NetInfo.new(id: params[:net_id])
  @net_info.stop_monitoring!(user: @user)

  @net = @net_info.net

  { ok: true }.to_json
rescue NetInfo::NotAuthorizedError
  status 401
  { error: 'not authorized' }.to_json
rescue NetInfo::NotFoundError
  status 404
  { error: true }.to_json
rescue NetInfo::ServerError => error
  status 502
  { error: error.message }.to_json
end

post '/api/message/:net_id' do
  require_user!

  message = params[:message].to_s.strip
    .tr("'ʼ'\u2018\u2019", "'")
    .tr("""\u201C\u201D", '"')
    .tr("-–—−⁃᠆", "-")
    .gsub("…", "...")

  message_with_silly_encoding = message.encode('ISO-8859-1', invalid: :replace, undef: :replace)

  if message_with_silly_encoding.empty?
    status 400
    return { error: 'no message sent' }.to_json
  end

  @net_info = NetInfo.new(id: params[:net_id])
  @net = @net_info.net

  content_type 'application/json'

  if @user.monitoring_net != @net
    status 401
    return { error: 'not monitoring this net' }.to_json
  end

  @net_info.send_message!(user: @user, message: message_with_silly_encoding)

  status 201
  { status: 'sent' }.to_json
rescue NetInfo::NotAuthorizedError => e
  status 401
  { error: e.message }.to_json
rescue NetInfo::RateLimitedError => e
  status 429
  { error: e.message }.to_json
rescue NetInfo::ServerError => e
  status 500
  { error: e.message }.to_json
end

post '/api/react/:message_id' do
  require_user!
  content_type 'application/json'

  ALLOWED_REACTIONS = %w[:thumbs_up: :thumbs_down: :heart: :joy: :open_mouth: :cry: :rage:].freeze

  reaction = params[:reaction].to_s.strip
  unless ALLOWED_REACTIONS.include?(reaction)
    status 400
    return { error: 'invalid reaction' }.to_json
  end

  message = Tables::Message.find(params[:message_id])
  net = message.net

  if @user.monitoring_net != net
    status 401
    return { error: 'not monitoring this net' }.to_json
  end

  reaction_record = Tables::MessageReaction.create!(
    net_id: net.id,
    message_id: message.id,
    reaction: reaction,
    call_sign: @user.call_sign,
    name: @user.name,
    user_id: @user.id,
    blocked: net.blocked_stations.pluck(:call_sign).include?(@user.call_sign),
  )

  Pusher::Client.from_env.trigger(
    "private-net-#{net.id}",
    'message_reaction',
    reaction: reaction_record.as_json
  )

  { ok: true }.to_json
rescue ActiveRecord::RecordNotUnique
  status 409
  { error: 'reaction already exists' }.to_json
end

delete '/api/react/:message_id' do
  require_user!
  content_type 'application/json'

  reaction = params[:reaction].to_s.strip
  message = Tables::Message.find(params[:message_id])
  net = message.net

  if @user.monitoring_net != net
    status 401
    return { error: 'not monitoring this net' }.to_json
  end

  reaction_record = Tables::MessageReaction.find_by!(
    message_id: message.id,
    reaction: reaction,
    user_id: @user.id
  )

  reaction_id = reaction_record.id
  reaction_record.destroy!

  Pusher::Client.from_env.trigger(
    "private-net-#{net.id}",
    'message_reaction_removed',
    reaction_id: reaction_id
  )

  { ok: true }.to_json
end

get '/api/group/:id/nets.json' do
  require_user!

  club = Tables::Club.find(params[:id])

  nets = club.closed_nets
             .where('started_at > ?', 60.days.ago)
             .order(started_at: :desc)
             .select(:id, :name, :frequency, :band, :mode, :started_at)
             .to_a
             .uniq { |n| [n.name.downcase, n.frequency] }

  content_type 'application/json'
  nets.to_json
rescue ActiveRecord::RecordNotFound
  status 404
  erb :missing_club
end

get '/api/admin/clubs.json' do
  require_admin!

  content_type 'application/json'
  attachment 'clubs.json'

  {
    clubs: Tables::Club.order(:name).map do |record|
      if record.logo_url.present?
        path = File.join(__dir__, 'public', record.logo_url)
        if File.exist?(path)
          logo = Base64.encode64(File.read(path))
        end
      end
      record.as_json.except('id', 'created_at', 'updated_at').merge(logo:)
    end
  }.to_json
end

get '/api/pusher/details/:net_id' do
  require_user!

  content_type 'application/json'
  {
    key: pusher_key,
    cluster: pusher_cluster,
    authEndpoint: "/pusher/auth/#{params[:net_id]}",
    channel: "private-net-#{params[:net_id]}",
  }.to_json
end

post '/api/pusher/auth/:net_id' do
  require_user!

  content_type 'application/json'
  Pusher::Client.from_env.authenticate("private-net-#{params[:net_id]}", params[:socket_id]).to_json
end

get '/group/:slug' do
  params[:slug] = CGI.unescape(params[:slug])
  @club = Tables::Club.find_by!(name: params[:slug])
  if @club.about_url.nil?
    status 404
    return erb :missing_club
  end

  @page_title = @club.name

  @canonical_nets = @club.canonical_nets.order(:canonical_name).to_a

  erb :club
rescue ActiveRecord::RecordNotFound
  status 404
  erb :missing_club
end

get '/group/:id/nets.json' do
  require_user!

  club = Tables::Club.find(params[:id])

  nets = club.closed_nets
             .where('started_at > ?', 60.days.ago)
             .order(:name, :frequency)
             .select(:id, :name, :frequency, :band, :mode, :started_at)
             .to_a
             .uniq { |n| [n.name.downcase, n.frequency] }

  content_type 'application/json'
  nets.to_json
rescue ActiveRecord::RecordNotFound
  status 404
  erb :missing_club
end

post '/admin/block_net' do
  require_admin!

  Tables::BlockedNet.create!(name: CGI.unescape(params[:name]), reason: params[:reason])
  redirect '/admin#blocked-nets'
end

post '/admin/unblock_net' do
  require_admin!

  Tables::BlockedNet.where(name: CGI.unescape(params[:name])).delete_all
  redirect '/admin#blocked-nets'
end

post '/admin/review/recreate-net' do
  require_admin!

  ReviewDemo.recreate_net!
  redirect '/admin#review'
end

post '/admin/review/delete-net' do
  require_admin!

  ReviewDemo.delete_net!
  redirect '/admin#review'
end

post '/admin/remove_closed_net_from_club' do
  require_admin!

  closed_net = Tables::ClosedNet.find(params[:id])
  closed_net.update!(club: nil)

  redirect "/closed-net/#{closed_net.id}"
end

get '/admin/clubs.json' do
  require_admin!

  content_type 'application/json'
  attachment 'clubs.json'

  {
    clubs: Tables::Club.order(:name).map do |record|
      if record.logo_url.present?
        path = File.join(__dir__, 'public', record.logo_url)
        if File.exist?(path)
          logo = Base64.encode64(File.read(path))
        end
      end
      record.as_json.except('id', 'created_at', 'updated_at').merge(logo:)
    end
  }.to_json
end

patch '/api/admin/clubs.json' do
  require_admin!

  existing = Tables::Club.all.each_with_object({}) { |c, h| h[c.name.downcase] = c }
  orig_count = existing.size
  created = 0
  updated = 0
  data = params[:file]['tempfile'].read
  JSON.parse(data)['clubs'].each do |row|
    raise 'bad' unless row['name'].present?
    if (logo = row.delete('logo'))
      path = File.join(__dir__, 'public', row['logo_url'])
      File.write(path, Base64.decode64(logo))
    end
    if (found = existing.delete(row['name'].downcase))
      found.attributes = row
      updated += 1 if found.changed?
      found.save!
    else
      Tables::Club.create!(row)
      created += 1
    end
  end
  if existing.size > orig_count * 0.5
    status 400
    erb 'deleting more than half!'
  else
    deleted = existing.size
    existing.values.each(&:destroy)
    erb "#{created} created, #{updated} updated, #{deleted} deleted"
  end
end

get '/pusher/details/:net_id' do
  require_user!

  content_type 'application/json'
  {
    key: pusher_key,
    cluster: pusher_cluster,
    authEndpoint: "/pusher/auth/#{params[:net_id]}",
    channel: "private-net-#{params[:net_id]}",
  }.to_json
end

post '/pusher/auth/:net_id' do
  require_user!

  content_type 'application/json'
  Pusher::Client.from_env.authenticate("private-net-#{params[:net_id]}", params[:socket_id]).to_json
end

get '/sitemap.txt' do
  content_type 'text/plain'
  names = (Tables::Net.pluck(:name) + Tables::ClosedNet.distinct(:name).pluck(:name)).uniq
  blocked_net_names = Tables::BlockedNet.pluck(:name)
  names.reject! do |name|
    Tables::BlockedNet.blocked?(name, names: blocked_net_names)
  end
  [
    "#{BASE_URL}/",
    names.map { |name| "#{BASE_URL}/net/#{url_escape(name)}" },
    Tables::Club.where.not(about_url: nil).pluck(:name).map { |name| "#{BASE_URL}/group/#{url_escape(name)}" },
  ].flatten.join("\n")
end

def get_user
  # Check for Bearer token auth first (mobile app)
  if (auth_header = request.env['HTTP_AUTHORIZATION'])
    token_string = auth_header.sub(/\ABearer\s+/i, '')
    api_token = Tables::ApiToken.find_by_raw_token(token_string)
    if api_token && !api_token.expired?
      user = api_token.user
      request.env['ragchew.auth_type'] = 'bearer'
      api_token.touch_last_used!
      return user
    end
  end

  # Fall back to session auth (web browser)
  if !session[:user_id] || !(user = Tables::User.find_by(id: session[:user_id]))
    return
  end

  request.env['ragchew.auth_type'] = 'session'
  user
end

def require_user!
  return if @user

  if request.env['HTTP_AUTHORIZATION'] || request.accept.include?('application/json')
    halt 401, { 'Content-Type' => 'application/json' }, { error: 'not authenticated' }.to_json
  else
    redirect '/'
  end
end

def require_admin!
  return if is_admin?

  if request.get?
    redirect '/login'
  else
    halt 401, 'not authorized'
  end
end

def require_net_logger_role!
  return if has_net_logger_role?

  halt 401, 'not authorized'
end

def check_if_already_started_a_net!(user)
  return unless (existing_net = user.logging_net)

  redirect "/net/#{url_escape existing_net.name}"
end

def fix_club_params(params)
  %i[full_name description logo_url about_url].each do |param|
    params[:club][param] = params[:club][param].presence
  end
  %i[override_about_url override_logo_url].each do |param|
    params[:club][param] = params[:club][param] == 'true'
  end
  %i[net_patterns net_list additional_net_patterns].each do |param|
    params[:club][param] = JSON.parse(params[:club][param]) if params[:club][param]
  end
  params[:club][:logo_url] = UpdateClubList.download_logo_url(@club, params[:club][:logo_url])
end

def set_closed_net_details
  @closed_net = Tables::ClosedNet.includes(:club).find(params[:id])
  @canonical_net = @closed_net.canonical_net
  @name = @canonical_net&.canonical_name || @closed_net&.name
  @checkin_count = @closed_net.checkin_count
  @message_count = @closed_net.message_count
  @monitor_count = @closed_net.monitor_count
  @net_count = Tables::Net.count
  @favorited_net = @user.favorite_nets.where(canonical_net_id: @canonical_net&.id).any? if @user

  @more_recent_closed_net = if @canonical_net
                              @canonical_net.closed_nets.where('started_at > ?', @closed_net.started_at).order(started_at: :desc).first
                            else
                              Tables::ClosedNet.where(name: @closed_net.name).where('started_at > ?', @closed_net.started_at).order(started_at: :desc).first
                            end
  @older_closed_net = if @canonical_net
                        @canonical_net.closed_nets.where('started_at < ?', @closed_net.started_at).order(started_at: :desc).first
                      else
                        Tables::ClosedNet.where(name: @closed_net.name).where('started_at < ?', @closed_net.started_at).order(started_at: :desc).first
                      end
  @open_net = @canonical_net&.representative_active_net || Tables::Net.find_by(name: @closed_net.name)
end

FavoriteDetail = Struct.new(:call_sign, :first_name, :last_name, :station, :monitoring, keyword_init: true)
FavoriteNetDetail = Struct.new(:canonical_net, :active_net, :last_closed_at, keyword_init: true)

def set_favorites
  favorites = @user.favorites.order(:call_sign).to_a
  stations = Tables::Station.where(call_sign: favorites.map(&:call_sign)).index_by(&:call_sign)
  monitoring_by_call_sign = Tables::Monitor.where(call_sign: favorites.map(&:call_sign)).includes(:net).group_by(&:call_sign)
  @favorite_details = favorites.map do |favorite|
    FavoriteDetail.new(
      call_sign: favorite.call_sign,
      first_name: favorite.first_name,
      last_name: favorite.last_name,
      station: stations[favorite.call_sign],
      monitoring: (monitoring_by_call_sign[favorite.call_sign] || []).select(&:net),
    )
  end

  favorite_nets = @user.favorite_nets.includes(:canonical_net).order(:net_name).to_a
  canonical_net_ids = favorite_nets.map(&:canonical_net_id).compact
  active_nets = Tables::Net.where(canonical_net_id: canonical_net_ids).group_by(&:canonical_net_id)
  recent_closed_ats = Tables::ClosedNet.where(canonical_net_id: canonical_net_ids)
                                       .group(:canonical_net_id)
                                       .maximum(:started_at)
  @favorite_net_details = favorite_nets.filter_map do |favorite_net|
    next unless favorite_net.canonical_net

    FavoriteNetDetail.new(
      canonical_net: favorite_net.canonical_net,
      active_net: favorite_net.canonical_net.representative_active_net || active_nets[favorite_net.canonical_net_id]&.max_by(&:started_at),
      last_closed_at: recent_closed_ats[favorite_net.canonical_net_id],
    )
  end
end

def firestore_client
  config = JSON.parse(ENV['FIREBASE_CONFIG'])
  @firestore_client ||= Google::Cloud::Firestore.new(project_id: config.fetch('project_id'), credentials: config)
rescue => e
  Honeybadger.notify(e)
  nil
end
