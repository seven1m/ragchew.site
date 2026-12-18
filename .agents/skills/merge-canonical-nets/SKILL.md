---
name: merge-canonical-nets
description: Investigate duplicate RagChew canonical nets, review suggested merges and consolidate user-approved groups using production session history.
---

# Merge canonical nets

Start read-only. Use the app's Rake tasks from the repository root or run them on the deployed container over SSH.

```sh
host=$(git remote get-url dokku | cut -d@ -f2 | cut -d: -f1)
net_task() {
  ssh "deploy@$host" "docker exec -i ragchew.site.web.1 bash -c 'source /app/.profile.d/ruby.sh && HONEYBADGER_LOGGING_LEVEL=ERROR bundle exec rake canonical_nets:$1'"
}
echo 'echolink|echo ?lk|grumpy' | net_task investigate
```

## Decide what belongs together

- Replace the example with a focused MySQL regex. The task searches canonical and logged names, then summarizes **all** sessions for each matching ID. Expand using aliases and callsigns to find previously merged groups outside the suggestion queue.
- For details use `ssh "deploy@$host" 'dokku mysql:connect netlogger'` with read-only queries. Check `nets`, `closed_nets`, `canonical_net_events`, `suggested_canonical_net_merges` and `ignored_canonical_net_suggestions`. History before tracking began is incomplete. Deduplicate repeated suggestions by member IDs.
- Compare frequencies, modes, club IDs, recurring net controls and loggers, local schedules and session overlap. Check every alias. A shared repeater can carry consecutive nets, as with K9BAR Anti-Viral and Traffic. Overlapping logs can indicate a handoff.
- Treat EchoLink Too, EchoLink 2, topic titles, operators and session numbers as clues. Confirm each variant independently. Set aside tests, ignored pairs, special events, conflicting clubs and ambiguous cases.
- Recommend a stable display name, preserve meaningful club identifiers and report IDs, session counts, evidence and exceptions. Keep application matching rules unchanged unless requested.

## Merge only authorized groups

Use the existing owner of the desired name as target when present. Prepare a JSON array like `[{"target":101,"sources":[102,103],"name":"Example Net"}]` with reviewed IDs. Save it as `plan.json` in a private directory outside Git.

```sh
umask 077
net_task preview_merge < plan.json > before.json
```

Check the names and IDs in the snapshot privately. It includes favorite records. Keep the file for recovery. Only apply with user authorization covering the plan.

```sh
net_task apply_merge < before.json
```

The task verifies session mappings and favorites inside the transaction. If data changed, review a fresh preview. After a disconnect, check the database before retrying. Verify surviving names, totals and manual activity entries, then report links to the surviving groups and any exclusions.
