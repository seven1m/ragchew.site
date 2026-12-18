require_relative '../canonical_net_merge'

namespace :canonical_nets do
  desc 'Find canonical groups by name or alias (read a MySQL regular expression from stdin)'
  task :investigate do
    query = $stdin.read.strip
    raise 'Provide a search pattern' if query.empty?

    connection = Tables::CanonicalNet.connection
    pattern = connection.quote(query.downcase)
    results = connection.select_all(<<~SQL)
      WITH sessions AS (
        SELECT canonical_net_id, name, frequency, band, mode, started_at, net_control, net_logger FROM nets
        UNION ALL
        SELECT canonical_net_id, name, frequency, band, mode, started_at, net_control, net_logger FROM closed_nets
      ), candidates AS (
        SELECT id FROM canonical_nets WHERE LOWER(canonical_name) REGEXP #{pattern}
        UNION
        SELECT canonical_net_id FROM sessions WHERE LOWER(name) REGEXP #{pattern}
      )
      SELECT c.id, c.canonical_name, c.club_id, COUNT(s.name) AS sessions,
             COUNT(DISTINCT BINARY s.name) AS spellings,
             MIN(s.started_at) AS first_seen, MAX(s.started_at) AS last_seen,
             GROUP_CONCAT(DISTINCT s.frequency) AS frequencies,
             GROUP_CONCAT(DISTINCT s.band) AS bands,
             GROUP_CONCAT(DISTINCT s.mode) AS modes,
             GROUP_CONCAT(DISTINCT HOUR(s.started_at)) AS utc_hours,
             GROUP_CONCAT(DISTINCT TRIM(s.net_control)) AS controls,
             GROUP_CONCAT(DISTINCT TRIM(SUBSTRING_INDEX(s.net_logger, '-', 1))) AS loggers
      FROM candidates k JOIN canonical_nets c ON c.id=k.id
      LEFT JOIN sessions s ON s.canonical_net_id=c.id
      GROUP BY c.id, c.canonical_name, c.club_id ORDER BY sessions DESC, c.id
    SQL
    results.each { |row| puts JSON.generate(row) }
  end

  desc 'Preview a JSON merge plan from stdin and print its recovery snapshot'
  task :preview_merge do
    puts CanonicalNetMerge.new(JSON.parse($stdin.read)).preview
  end

  desc 'Apply a reviewed recovery snapshot from stdin if the data is unchanged'
  task :apply_merge do
    snapshot = JSON.parse($stdin.read)
    CanonicalNetMerge.new(snapshot.fetch('plan')).apply!(snapshot)
    puts "Merged #{snapshot.fetch('nets').size} groups into #{snapshot.fetch('plan').size} canonical nets"
  end

  desc 'Backfill canonical net ids for existing nets, closed nets, and favorite nets'
  task :backfill do
    net_scope = Tables::Net.where(canonical_net_id: nil)
    closed_net_scope = Tables::ClosedNet.where(canonical_net_id: nil)
    favorite_net_scope = Tables::FavoriteNet.where(canonical_net_id: nil)
    canonical_net_scope = Tables::CanonicalNet.where(club_id: nil)

    puts "Starting canonical net backfill"
    puts "  nets missing: #{net_scope.count}"
    puts "  closed nets missing: #{closed_net_scope.count}"
    puts "  favorite nets missing: #{favorite_net_scope.count}"
    puts "  canonical nets missing club: #{canonical_net_scope.count}"

    names = (
      net_scope.pluck(:name) +
      closed_net_scope.pluck(:name) +
      favorite_net_scope.pluck(:net_name)
    ).compact.map(&:strip).reject(&:empty?).uniq

    puts "Ensuring canonical names for #{names.size} unique raw names"

    names.each do |name|
      CanonicalNetResolver.ensure_for_name!(name)
    end

    backfill_scope('nets', net_scope) do |net|
      canonical_net = CanonicalNetResolver.resolve(net.name) || CanonicalNetResolver.ensure_for_name!(net.name)
      net.update_columns(canonical_net_id: canonical_net.id)
    end

    backfill_scope('closed nets', closed_net_scope) do |closed_net|
      canonical_net = CanonicalNetResolver.resolve(closed_net.name) || CanonicalNetResolver.ensure_for_name!(closed_net.name)
      closed_net.update_columns(canonical_net_id: canonical_net.id)
    end

    backfill_scope('favorite nets', favorite_net_scope) do |favorite_net|
      canonical_net = CanonicalNetResolver.resolve(favorite_net.net_name) || CanonicalNetResolver.ensure_for_name!(favorite_net.net_name)
      existing = Tables::FavoriteNet.find_by(user_id: favorite_net.user_id, canonical_net_id: canonical_net.id)
      if existing && existing.id != favorite_net.id
        favorite_net.destroy!
      else
        favorite_net.update_columns(canonical_net_id: canonical_net.id, net_name: canonical_net.canonical_name)
      end
    end

    backfill_scope('canonical net clubs', canonical_net_scope) do |canonical_net|
      club_id = canonical_net.nets.where.not(club_id: nil).pick(:club_id) ||
                canonical_net.closed_nets.where.not(club_id: nil).pick(:club_id)
      canonical_net.update_columns(club_id:) if club_id
    end

    puts "Backfill complete"
    puts "  nets missing: #{Tables::Net.where(canonical_net_id: nil).count}"
    puts "  closed nets missing: #{Tables::ClosedNet.where(canonical_net_id: nil).count}"
    puts "  favorite nets missing: #{Tables::FavoriteNet.where(canonical_net_id: nil).count}"
    puts "  canonical nets missing club: #{Tables::CanonicalNet.where(club_id: nil).count}"
  end

  desc 'Rebuild cached canonical net merge suggestions'
  task :build_suggestions do
    CanonicalNetResolver.rebuild_cached_suggestions!(progress: ->(message) { puts message })
  end
end

def backfill_scope(label, scope, batch_size: 1000)
  total = scope.count
  processed = 0
  puts "Processing #{label}: #{total} rows"

  scope.find_each(batch_size:) do |record|
    yield record
    processed += 1
    if (processed % batch_size).zero? || processed == total
      puts "  #{label}: #{processed}/#{total}"
    end
  end
end
