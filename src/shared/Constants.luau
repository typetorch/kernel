--!strict
-- Kernel constants shared by the server and client halves. See ../../../plans/01-kernel.md.

return {
	-- Bump only when the kernel <-> framework contract changes (artifacts declare the API they need).
	KERNEL_API = 1,
	-- The single version source: package.json "version" must match (typetorch kernel deploy checks). The build (git
	-- commit) and content hash are stamped by kernel deploy as attributes on ServerScriptService.TypeTorchKernel
	-- (KernelCommit, KernelHash); see status().kernelBuild.
	KERNEL_VERSION = "0.6.0",

	-- The kernel's DataStore: durable heads, deployments, private records, events, and (0.3.8) the signed settings.
	DATASTORE = "TypeTorch",
	-- 0.3.8 (plans/20): THE SIGNED SETTINGS RECORD, key SETTINGS_KEY in DATASTORE, written only by the CLI and signed
	-- with both prod keys (Settings.luau). It replaces every ConfigService key (TypeTorch, TypeTorchFleet,
	-- TypeTorchAccess, TypeTorchAnalytics). Read at boot, at most every SETTINGS_REFRESH_SECONDS from the sync tick, and
	-- after a ping ({ k = "settings", s = seq } on DEPLOY_TOPIC) at most every SETTINGS_PING_GAP seconds. The body is
	-- at most SETTINGS_BODY_MAX bytes, its `game` field at most SETTINGS_GAME_MAX.
	SETTINGS_KEY = "settings",
	SETTINGS_REFRESH_SECONDS = 55,
	SETTINGS_PING_GAP = 5,
	SETTINGS_BODY_MAX = 32768,
	SETTINGS_GAME_MAX = 16384,
	-- 0.3.8: DETACHED JOBS (api:runDetached, Api.luau): game code run on a kernel thread, so a generation's hard stop
	-- can't cut it off (a ProfileStore load, save or release). At most DETACHED_MAX run at once per server; one that
	-- runs longer than DETACHED_SLOW seconds is logged once.
	DETACHED_MAX = 256,
	DETACHED_SLOW = 60,
	-- Fast path for deploys; the poll below is the backup (MessagingService delivery is best-effort). The kernel's one
	-- control topic: it also carries the settings ping ({ k = "settings", s }, 0.3.8), the peers' roll call ask
	-- ({ rc = 1, ... }, 0.3.6), the remote debug wake ({ k = "rd", j = JobId }, 0.5.1, RD_WAKE_GAP) and (0.5.7) the
	-- live map wake ({ k = "lm" }, LD_LM_WAKE_GAP), none a deploy.
	DEPLOY_TOPIC = "TypeTorch/deploy",
	-- 0.2.3: remote experiment pins (A/B) from Manage > Servers: { j?, pct?, a?, b, by, t, unpin? }.
	PIN_TOPIC = "TypeTorch/pin",
	-- A pin message older (or newer) than this many seconds by its `t` is ignored.
	PIN_MAX_AGE = 120,
	-- 0.3: a hint to re-read the key asset (signing keys) now; content ignored, rate-limited (plans/03).
	REKEY_TOPIC = "TypeTorch/rekey",
	-- 0.3: the key asset is re-read about this often anyway.
	KEYS_REFRESH_SECONDS = 600,
	-- 0.3.2 BOOT BUDGET (user requirement): a new server runs a playable generation within BOOT_BUDGET seconds of the
	-- kernel starting, in every path (plans/01 "Boot budget"). The boot reads (key asset, the settings, both copies of
	-- the heads, the private record, the deployment list) all start at once; boot waits for them at most BOOT_READS_WAIT
	-- seconds from the kernel start (a read that already failed isn't waited for; slow ones land later).
	BOOT_BUDGET = 15,
	BOOT_READS_WAIT = 3,
	-- A prod server waits at most this long (from the kernel start) for the key asset before it checks signatures;
	-- after that the fallback key decides until the key asset loads (the strict rule, unchanged). 0.3.0: 10.
	KEYS_BOOT_WAIT = 3,
	-- 0.5.10 (audit C3): MemoryStore down during a deploy: each server waits up to this long (random) before its durable
	-- heads/deployments write, and skips it when the durable copy already has the head.
	DURABLE_FALLBACK_JITTER = 15,
	-- A player-owned private server's owner dev check (web calls) at boot; slower: the default branch, then re-checked.
	BOOT_OWNER_CHECK = 2,
	-- Boot attempts (while nothing has run yet, within BOOT_BUDGET): LoadAsset at most BOOT_LOAD_TIMEOUT and ready() at
	-- most BOOT_READY_TIMEOUT seconds, both cut to the time left before BOOT_DEADLINE, but never below BOOT_LATE_LOAD /
	-- BOOT_LATE_READY. A head that ran out of time is retried in the background (normal timeouts) and swapped to when it
	-- works; the next candidate boots meanwhile.
	BOOT_DEADLINE = 12,
	BOOT_LOAD_TIMEOUT = 4,
	BOOT_READY_TIMEOUT = 6,
	BOOT_LATE_LOAD = 2,
	BOOT_LATE_READY = 3,
	-- 0.3 (P-K4): a generation's stop function gets this many seconds, then the hard stop runs anyway.
	STOP_DEADLINE = 5,
	-- 0.3 (P-K2): a deploy whose payload failed to LOAD is retried after these delays (seconds), then reported.
	LOAD_RETRY_DELAYS = { 5, 15, 60, 60, 60 },
	POLL_SECONDS = 60,
	-- 0.3.5 (durable heads): the DataStore copy of the heads is read at most this often by the sync loop (the CLI writes
	-- that copy after every deploy, so a deploy no running server heard is found). One GetAsync per server per minute.
	HEADS_DURABLE_SECONDS = 55,
	-- Deployment history entries kept in the in-game DataStore key "deployments" (dev menu artifact picker).
	DEPLOYMENTS_KEPT = 100,

	-- A generation must call ready() within this long or the kernel rolls back (swaps; boot: BOOT_READY_TIMEOUT).
	READY_TIMEOUT = 20,
	-- 0.3.2 (audit P-F1): the health window. A generation whose onStart failed (reported by the framework), or whose
	-- own scripts raised HEALTH_ERRORS errors, within HEALTH_WINDOW seconds of ready is rolled back to the last known
	-- good artifact, which is then marked failed on this server.
	-- 0.3.7: these are the defaults. A build carries its own (typetorch.json "health", stamped by `typetorch build` on
	-- the payload root as HealthErrors, HealthWindow and HealthRollback); a value outside the bounds below falls back to
	-- the default (Health.luau). The CLI checks the same bounds.
	HEALTH_WINDOW = 30,
	HEALTH_ERRORS = 3,
	HEALTH_ERRORS_MIN = 1,
	HEALTH_ERRORS_MAX = 100,
	HEALTH_WINDOW_MIN = 5,
	HEALTH_WINDOW_MAX = 300,
	-- 0.3.2 (audit P-K3): at most this many last-known-good candidates are tried after one failure.
	LKG_MAX_TRIES = 5,
	-- 0.3.2: BindToClose gives the running generation's onClose handler at most this long (Roblox allows 30 s).
	CLOSE_DEADLINE = 20,
	-- 0.3.2 (audit P-K8): MessagingService subscriptions that fail are retried after these delays (seconds), then
	-- every last delay for as long as the server runs.
	SUBSCRIBE_RETRY_DELAYS = { 5, 15, 30, 60 },
	-- 0.3.2 (audit P-K8): a private/reserved server's stored branch is read at boot with these retry delays (in the
	-- background: boot waits BOOT_READS_WAIT at most, then a late answer is applied with a swap).
	PRIVATE_READ_RETRY_DELAYS = { 1, 2, 4 },
	-- 0.3.2 (audit P-K9): a failed badge, group rank or group list web call counts as "no" for this long before the
	-- next call (a Roblox outage must not turn every dev check into a web call).
	ACCESS_FAILURE_CACHE = 30,

	-- 0.3.2 (audit P-O1): the kernel writes nothing itself. api:fleetStatus() gives this server's heartbeat table and
	-- api:onDeployReport(fn) one report per deploy outcome (the framework's analytics engine forwards them); the last
	-- REPORTS_KEPT reports are kept and replayed to each new listener (api:deployReports()).
	REPORTS_KEPT = 20,
	-- 0.3.2 (user decision): the kernel also sends its fleet data itself, live and whatever the generation does, to the
	-- dev's fleet API, when the signed settings hold `fleet` = { url, token } (Fleet.luau; 0.3.2-0.3.7: the ConfigService
	-- key TypeTorchFleet).
	-- The settings are read at boot and every this many seconds.
	FLEET_SETTINGS_SECONDS = 300,
	-- A heartbeat (the fleet status) at least this often, and right after a swap, a health change or (at most once per
	-- FLEET_PLAYERS_GAP s) a player count change.
	FLEET_HEARTBEAT_SECONDS = 30,
	FLEET_PLAYERS_GAP = 5,
	-- Health and trusted-head changes are looked at this often (they send a heartbeat and maybe an alert).
	FLEET_WATCH_SECONDS = 5,
	-- 0.5.7: a worse health state (degraded / failed / unverified) alerts only once it held this many watch ticks in a
	-- row, and no tick counts while a swap or a last-known-good restore holds the swap lock (no generation runs for a
	-- moment then: a deploy, a branch switch or a slow boot used to raise a false critical health_failed).
	HEALTH_ALERT_TICKS = 2,
	-- A failed request (no answer, HTTP 429 or 5xx) is retried after these delays, then dropped; other 4xx: dropped.
	FLEET_RETRY_DELAYS = { 1, 3, 9 },
	-- 0.3.9 (NetFail errors from a dead quick tunnel, every server in lockstep): every wait gets +-FLEET_JITTER. A request
	-- whose retries all failed is a failed cycle: the sender then waits FLEET_HEARTBEAT_SECONDS x 2^(n-1) for the n-th
	-- failed cycle in a row, at most FLEET_BACKOFF_MAX s; a 401, 403 or 404 holds it off FLEET_AUTH_HOLD s (a wrong
	-- token or URL won't fix itself). One success resets both. At most one "unreachable" line (with the reason) per
	-- FLEET_LOG_GAP s, and one "work again" line after an outage.
	FLEET_JITTER = 0.25,
	FLEET_BACKOFF_MAX = 300,
	FLEET_AUTH_HOLD = 300,
	FLEET_LOG_GAP = 60,
	-- Reports, alerts and closing requests waiting at most (the oldest go first when it is full).
	FLEET_QUEUE_MAX = 100,
	-- At most this many requests per minute (burst 10), whatever happens: HttpService's 500/min is the game's too.
	FLEET_RATE_PER_MINUTE = 30,
	-- 0.5.9: api:reserveServer() (game code reserving a server on this server's branch) at most this many times per
	-- sliding minute per server: each call is a ReserveServer plus a DataStore UpdateAsync (the private/<id> record).
	RESERVE_PER_MINUTE = 20,
	-- One alert per code per this many seconds (an error spike: 5 minutes).
	FLEET_ALERT_GAP = 60,
	FLEET_SPIKE_GAP = 300,
	-- An error spike: this many errors from the running generation's scripts within 60 s.
	FLEET_ERROR_SPIKE = 20,
	-- 0.5.7 (plans/34): api:debugColumnsChanged() (the game's fleet column values changed) and a declaration change
	-- send a coalesced heartbeat, at most one per FLEET_COLUMNS_GAP s (so does a reply's `xq = 1`). A column whose
	-- getter failed goes out as JSON null: FLEET_NULL stands for it in the body until it is encoded (longer than any
	-- column string, so a game value can't be it).
	FLEET_COLUMNS_GAP = 10,
	FLEET_NULL = "__typetorch_json_null__________________________________________________________________",
	-- Old client trees stay this long after a swap so clients can stop their old generation first.
	CLIENT_TREE_GRACE = 30,
	-- Random delay before a public server fetches a new deploy, so all servers don't hit LoadAsset at once.
	PUBLIC_JITTER_SECONDS = 10,

	-- Kernel-internal transport channels (game channels never start with "__tt/").
	CHANNEL_RESYNC = "__tt/resync",
	CHANNEL_NOTICE = "__tt/notice",
	CHANNEL_DEV = "__tt/dev",
	CHANNEL_EVENT = "__tt/event",
	-- 0.2.2: a swap is coming ({reason, branch, artifactId, commit, eta}) or was called off ({cancelled = true}).
	CHANNEL_PENDING = "__tt/pending",
	-- 0.3.2 (audit P-K7): client -> server, tagged "*": how this client's generation start went
	-- ({g = generation name, ok, e = error?, ms, retried?}).
	CHANNEL_CLIENT = "__tt/client",
	-- 0.3.2 (P-K7): a client generation that failed to start is tried once more after this many seconds.
	CLIENT_RETRY_SECONDS = 2,
	-- 0.3.4 (owner switch): client -> server, tagged "*": { id, branch? | assetId? } asks the kernel to switch THIS server
	-- to a branch or load a build here, for the requesting player; server -> client: { id, ok, error?, generation?,
	-- queued? }. One request per player per SWITCH_GAP seconds (2 s, like the dev menu's swaps).
	CHANNEL_SWITCH = "__tt/switch",
	SWITCH_GAP = 2,

	-- 0.3.6 NEVER AN EMPTY SERVER (user requirement: "IN NO POSSIBLE WAY players should load into an empty baseplate";
	-- plans/01 "Never an empty server", src/server/Fallback.luau).
	-- Hold: until the first generation is ready, characters don't spawn (Players.CharacterAutoLoads off) and the kernel
	-- client shows its holding screen. A Players attribute HOLD_ATTRIBUTE = false opts a game out of the character part
	-- (games that spawn characters themselves); default on.
	HOLD_ATTRIBUTE = "TypeTorchHoldCharacters",
	-- server -> client, tagged "*": "move" (this player is being moved to another server) or "load" (client code re-sent).
	CHANNEL_HOLD = "__tt/hold",
	-- 0.5.14: CHANNEL_HOLD also takes "clear": a soft shutdown's move failed, the player plays on here (SoftShutdown.luau).
	-- The backup payload `typetorch kernel deploy` bakes into the place (the prod head's payload, modules only):
	-- ServerStorage.<BACKUP_NAME>, attributes BackupArtifactId, BackupSeq, BackupBranch, BackupChannel, BackupAt.
	BACKUP_NAME = "TypeTorchBackup",
	-- When a fallback is ready (a peer build or the backup), no new boot candidate starts after this many seconds from
	-- the kernel start; the rest are retried in the background. Keeps the backup inside the boot budget.
	FALLBACK_AT = 9,
	-- Peers (a kernel roll call): an ask { rc = 1, q, j, b, t } rides DEPLOY_TOPIC (every kernel subscribes to it, so
	-- no new permanent subscription); kernels on branch `b` that run a healthy generation for PEER_MIN_UPTIME seconds
	-- answer on "<PEER_TOPIC>/<asker JobId>" after up to PEER_REPLY_JITTER s (at most PEER_REPLIES_PER_MINUTE a minute,
	-- one per asker per PEER_REPLY_GAP s, never to an ask older than PEER_ASK_MAX_AGE s). The asker collects for
	-- PEER_COLLECT s (less once PEER_ENOUGH replied) and keeps the list PEER_CACHE s.
	PEER_TOPIC = "TypeTorch/peers",
	PEER_COLLECT = 2,
	PEER_ENOUGH = 6,
	PEER_MIN_UPTIME = 30,
	PEER_REPLY_JITTER = 0.5,
	PEER_REPLIES_PER_MINUTE = 12,
	PEER_REPLY_GAP = 5,
	PEER_ASK_MAX_AGE = 30,
	PEER_CACHE = 15,
	-- Recovery: while the backup (or nothing) runs, the head, the last known good and peers are retried after these
	-- delays (then every last delay) until the head runs.
	RECOVER_DELAYS = { 15, 30, 60 },
	-- Nothing runs after BOOT_BUDGET (or for TELEPORT_GRACE s later in the server's life): players are moved to another
	-- server of the branch. A player still here TELEPORT_RETRY s after a teleport is tried again, at most TELEPORT_TRIES
	-- times; one who arrives with a bounce count of BOUNCE_MAX is kicked with KICK_MESSAGE instead.
	TELEPORT_GRACE = 5,
	TELEPORT_RETRY = 10,
	TELEPORT_TRIES = 3,
	BOUNCE_MAX = 3,
	KICK_MESSAGE = "Servers are restarting. Please rejoin in a minute.",
	CLIENT_KICK_MESSAGE = "The game didn't load. Please rejoin.",
	-- (0.3.6-0.3.7 read the dev lists from the ConfigService key TypeTorchAccess; 0.3.8: the signed settings' `access`.)
	-- 0.3.6 (plans/18): the stored `heads` key holds at most this many branches; a deploy message for a NEW branch
	-- beyond it isn't recorded (the CLI's durable copy still has it). Prod servers also ignore messages for branches they
	-- don't know (not in the settings' `channels`, not in the stored heads) unless the message is signed.
	HEADS_MAX_BRANCHES = 32,
	-- server -> client, tagged "*": { g } the client tree of generation g was re-sent to PlayerGui.TypeTorchResend (once,
	-- after the client's own retry failed); the client waits at most CLIENT_RESEND_WAIT s for it.
	CHANNEL_RESEND = "__tt/resend",
	CLIENT_RESEND_WAIT = 15,

	-- 0.3.8 GAME MESSAGING (plans/19 item 4; src/server/Messaging.luau; plans/01 "Game messaging"). Roblox's
	-- MessagingService limits (create.roblox.com MessagingService "Limitations", checked 2026-10-06): a message is at most
	-- 1 KiB; a game server sends at most 600 + 240 x players messages a minute; a topic receives at most 40 + 80 x servers
	-- messages a minute (every subscribed server receiving a message counts, so about 80 messages a minute on one topic
	-- for the whole universe); the whole game receives 400 + 200 x servers a minute; a server holds at most 20 + 8 x
	-- players subscriptions and makes at most 240 subscribe requests a minute.
	-- Game topics ("anticheat", "announce", ...) ride ONE kernel-held topic, subscribed on first use and held for the
	-- server's life (a swap never subscribes again); listeners belong to their generation.
	GAME_TOPIC = "TypeTorch/game",
	-- The framework's roll call asks (Manage > Servers, TypeTorch.servers()) arrive on this topic; 0.3.8 holds it for the
	-- running generation (api:onRollCall) instead of every generation subscribing again. Same protocol as before.
	ROLLCALL_TOPIC = "TypeTorch/rollcall",
	-- The envelope as published, counted JSON-escaped (the worst case of how Roblox may count it), must fit this.
	MESSAGE_MAX_BYTES = 1000,
	-- A game topic name: 1-64 characters of [%w_%-.:/], not starting with "__" (reserved).
	MESSAGING_TOPIC_MAX = 64,
	-- Data: JSON-compatible values only, nested at most this deep.
	MESSAGING_DEPTH_MAX = 16,
	-- This server publishes game messages at most MESSAGING_PUBLISH_BASE + MESSAGING_PUBLISH_PER_PLAYER x players a minute
	-- (a quarter of Roblox's per-server send limit; the kernel, the roll call and the game's own MessagingService use share
	-- the rest), bursts of MESSAGING_BURST.
	MESSAGING_PUBLISH_BASE = 150,
	MESSAGING_PUBLISH_PER_PLAYER = 60,
	MESSAGING_BURST = 20,
	-- Every server sees every game message, so each one knows the universe's rate on the game topic. At this many messages
	-- in the last 60 s, publishes wait (with jitter) until the rate drops: the universe stays under Roblox's per-topic
	-- receive limit (about 80 a minute) cooperatively.
	MESSAGING_TOPIC_SOFT = 60,
	-- Queued publishes wait at most MESSAGING_MAX_DELAY s (then dropped, counted, warned); at most MESSAGING_QUEUE_MAX wait.
	MESSAGING_QUEUE_MAX = 100,
	MESSAGING_MAX_DELAY = 30,
	-- A failed PublishAsync is retried after these delays (seconds), then the message is dropped.
	MESSAGING_RETRY_DELAYS = { 1, 3, 9 },
	-- Messages that arrive while a swap runs (no listener for their topic yet) are kept this long, at most
	-- MESSAGING_REPLAY_MAX, and replayed to the next generation's first listener of their topic.
	MESSAGING_REPLAY_SECONDS = 10,
	MESSAGING_REPLAY_MAX = 50,
	-- One "messaging" warning line (throttled, dropped, failing) per this many seconds at most.
	MESSAGING_WARN_GAP = 60,

	-- 0.3.8 LOADING SCREENS (plans/19 item 13). The kernel client sets, on its own script (client-side attributes):
	-- ClientReady = true once this player's first client generation runs, ClientGeneration = the running one's name, and
	-- Holding = the holding screen's mode ("start" | "load" | "move") while the kernel would show it. The game configures
	-- its screen with attributes on ReplicatedFirst (or, stamped by `kernel deploy`, on ServerScriptService.TypeTorchKernel
	-- as BootScreen / KernelScreen, which win); the server kernel copies them onto the kernel client script at once:
	--   TypeTorchBootScreen = "<name>": the kernel clones ReplicatedFirst.<name> (a ScreenGui) into PlayerGui at once and
	--     removes it when the first client generation runs (at most BOOT_SCREEN_TIMEOUT s);
	--   TypeTorchKernelScreen = false: the game shows its own loading screen; the kernel's "Starting..." screen stays off
	--     until the first client generation ran (moves always show it).
	BOOT_SCREEN_ATTRIBUTE = "TypeTorchBootScreen",
	KERNEL_SCREEN_ATTRIBUTE = "TypeTorchKernelScreen",
	BOOT_SCREEN_WAIT = 5,
	BOOT_SCREEN_TIMEOUT = 60,

	-- 0.3.9 THE HOLD, AFTER "Starting..." STAYED UP ON A RUNNING SERVER. ReplicatedFirst is replicated once, when a player
	-- joins (later server changes there don't reach that client), so the `Hold` attribute on the kernel client script is
	-- only the join snapshot; ReplicatedStorage.TypeTorch's `Hold` (with `HoldReason`) is the live value clients follow.
	-- The server releases a "start" hold the watchdog still finds on while a generation runs, after HOLD_STUCK_RELEASE s
	-- (a bookkeeping bug: warned). The client drops its "Starting..." screen by itself when its own generation runs, the
	-- server has an ActiveGeneration, and the hold still says "start" after CLIENT_HOLD_FAILSAFE s (warned with the state
	-- it saw; "move" holds are real and never dropped). KernelClient hard-codes the client value (it runs before this
	-- module can be required).
	HOLD_STUCK_RELEASE = 3,
	CLIENT_HOLD_FAILSAFE = 5,
	-- ScreenGui DisplayOrders: the holding screen covers every game UI; the framework's dev menu (and its button) sits
	-- above it (HOLD_DISPLAY_ORDER + 100), so a dev can open it while the screen is up.
	HOLD_DISPLAY_ORDER = 2147483000,
	-- 0.3.9 /tt rollback on a server with no earlier generation: the branch's previous heads. The CLI (and the kernel's own
	-- durable writes) keep the last PREV_HEADS_KEPT heads of a branch as `prev` (newest first) on heads.<branch> in the
	-- DataStore copy only (MemoryStore copies never carry it: a hash map item is at most 32 KB).
	PREV_HEADS_KEPT = 3,

	-- 0.4.0 (plans/21 C): ONE BACKEND. The signed settings' `backend` = { url, key, analytics? } replaces `fleet` (and
	-- the framework's `analytics`); both old fields are still read when `backend` is missing. One URL and one key:
	-- heartbeats to <url>/v1/fleet/*, events to <url>/v1/ingest (the framework), error reports to <url>/v1/errors.
	ERRORS_PATH = "/v1/errors",

	-- 0.4.0 ERROR REPORTS (problem 19; src/server/Errors.luau). Server errors (ScriptContext.Error, LogService error lines)
	-- and client errors (the kernel client forwards its own on CHANNEL_ERRORS) are templated (players' names, display
	-- names and UserIds become <player.name>, <player.display_name>, <player.user_id>), fingerprinted (template + top
	-- stack line), counted per minute with the analytics ids (pids) of the players affected, and posted to the backend
	-- in batches. The backend's limits (POST /v1/errors): <= 200 items, 512 KB (2 MB inflated), 30 requests a minute per
	-- JobId; template <= 1000 characters, stack <= 4000, count 1..1e6, pids <= 50 (10 on the hardened backend: the cap here), lastAt - firstAt <= 10 minutes (items are per minute), times within the last 7 days.
	-- client -> server, tagged "*": { e = { { m = message, s = stack?, n = count, g = generation? }, ... }, d = dropped }.
	CHANNEL_ERRORS = "__tt/errors",
	-- A batch goes out at most this often while errors wait (jittered), and at most ERRORS_RATE_PER_MINUTE requests a
	-- minute (burst 2) whatever happens.
	ERRORS_FLUSH_SECONDS = 15,
	ERRORS_RATE_PER_MINUTE = 6,
	-- Bounded memory: error kinds held (template + one stack each), per-minute items waiting, items per request, the raw
	-- JSON per request (gzip makes it far smaller than the backend's 512 KB).
	ERRORS_KINDS_MAX = 200,
	ERRORS_ITEMS_MAX = 600,
	ERRORS_BATCH_MAX = 200,
	ERRORS_BATCH_BYTES = 400000,
	ERRORS_TEMPLATE_MAX = 1000,
	ERRORS_STACK_MAX = 4000,
	ERRORS_PIDS_MAX = 10,
	ERRORS_COUNT_MAX = 1000000,
	-- Items older than this (seconds) are dropped unsent (the backend refuses anything older than 7 days).
	ERRORS_MAX_AGE = 6 * 86400,
	-- At most this many errors are looked at per second (templated or counted); the rest are only counted as dropped.
	ERRORS_RECORD_PER_SECOND = 500,
	-- A player who left is still templated (and their pid kept) this many seconds.
	ERRORS_LEFT_SECONDS = 120,
	-- Clients: one batch per ERRORS_CLIENT_GAP s at most, ERRORS_CLIENT_BATCH entries each (the server takes one per
	-- ERRORS_CLIENT_SERVER_GAP s per player and drops the rest, counted); a client's count per entry is capped.
	ERRORS_CLIENT_GAP = 10,
	-- 0.5.10 (audit S7): client start reports (__tt/client) taken per player per minute; the rest are dropped.
	CLIENT_REPORTS_PER_MINUTE = 20,
	ERRORS_CLIENT_SERVER_GAP = 5,
	ERRORS_CLIENT_BATCH = 10,
	ERRORS_CLIENT_COUNT_MAX = 1000,
	ERRORS_CLIENT_MESSAGE_MAX = 1000,
	ERRORS_CLIENT_STACK_MAX = 2000,

	-- 0.4.0 THE BUDGET VIEW (problem 25; src/server/Budget.luau): every DataStore, MemoryStore, HTTP and MessagingService
	-- request TypeTorch makes, per minute and per caller, next to Roblox's limits for the current player count (the
	-- formulas and their sources are in Budget.luau). At most BUDGET_KEYS_MAX (caller, kind, op) counters.
	BUDGET_KEYS_MAX = 96,

	-- 0.5.0 REMOTE DEBUG (plans/25; src/server/RemoteDebug.luau). The explorer's /servers/<JobId> page asks the backend to
	-- watch this server; the heartbeat reply then carries `rd = 1` and this server long-polls the backend for commands
	-- (RD_COMMANDS_PATH, held up to RD_POLL_WAIT s), runs each read-only op on a kernel thread and posts the answers
	-- (RD_RESULTS_PATH). It polls while the backend says it is watched and RD_IDLE_SECONDS after the last command or
	-- watch signal, never otherwise. Only ops in RD_OPS run; at most RD_COMMANDS_PER_MINUTE (burst RD_COMMANDS_BURST);
	-- each gets RD_OP_TIMEOUT s; an answer over RD_RESULT_MAX bytes of JSON is refused. Callers must be owners.
	RD_COMMANDS_PATH = "/v1/fleet/commands",
	RD_RESULTS_PATH = "/v1/fleet/results",
	RD_POLL_WAIT = 8,
	-- At least this long between two polls that brought nothing (a backend that answers at once can't make a tight loop).
	RD_POLL_GAP = 2,
	RD_IDLE_SECONDS = 60,
	RD_COMMANDS_PER_MINUTE = 30,
	RD_COMMANDS_BURST = 10,
	RD_OP_TIMEOUT = 10,
	RD_RESULT_MAX = 200000,
	-- Failed polls in a row before the session ends (the next watched heartbeat starts a new one); a 401/403/404 holds
	-- new sessions off RD_AUTH_HOLD s.
	RD_FAILURES_MAX = 3,
	RD_RETRY_SECONDS = 5,
	RD_AUTH_HOLD = 300,
	-- 0.5.1 INSTANT WAKE (plans/25 "Instant wake"): when the explorer starts watching a server that isn't polling, the
	-- backend publishes { k = "rd", j = JobId } on DEPLOY_TOPIC (Open Cloud Messaging; unsigned). The server with that
	-- JobId starts its session at once, as if a heartbeat reply said rd = 1; its first poll asks the backend whether it is
	-- really watched, so a forged wake costs one poll. Other JobIds and malformed wakes are ignored; at most one wake per
	-- RD_WAKE_GAP s is acted on.
	RD_WAKE_GAP = 10,
	-- The read-only ops (v1): the kernel's own, and the ones the running generation answers through api:onRemoteDebug.
	-- 0.6.0 (plans/37 v2): `exec` runs a SIGNED Luau snippet (RemoteExec.luau); not read-only, but only for a request
	-- signed by a main prod key of the loaded key asset and only where the signed settings' backend.exec allows it.
	RD_KERNEL_OPS = { "status", "builds", "budget", "logs", "players", "player.logs", "errors", "exec" },
	RD_FRAMEWORK_OPS = { "modules", "state", "assets", "network", "dex.children", "dex.props" },
	-- server -> client, tagged "*": { id, since } asks this client for its log ring; client -> server, tagged "*":
	-- { id, logs } (the asked player only, once, within RD_CLIENT_LOGS_TIMEOUT s; at most RD_CLIENT_LOGS_MAX entries
	-- and RD_CLIENT_LOGS_BYTES bytes are kept).
	CHANNEL_RDLOGS = "__tt/rdlogs",
	RD_CLIENT_LOGS_TIMEOUT = 5,
	RD_CLIENT_LOGS_MAX = 200,
	RD_CLIENT_LOGS_BYTES = 64000,

	-- 0.5.7 LIVE DEBUG (plans/34; src/server/LiveDebug.luau). The game's declarations (api:debugDeclare): fleet columns,
	-- read-only commands (op `game.<name>`, through RemoteDebug's checks) and streams. Names ^[a-z][a-z0-9_]{0,31}$; at
	-- most LD_COLUMNS_MAX columns, LD_COMMANDS_MAX commands, LD_STREAMS_MAX streams; labels LD_LABEL_MAX characters,
	-- descriptions LD_DESCRIPTION_MAX, a column's string value LD_VALUE_TEXT_MAX; stream rates LD_HZ_MIN..LD_HZ_MAX.
	LD_COLUMNS_MAX = 16,
	LD_COMMANDS_MAX = 32,
	LD_STREAMS_MAX = 8,
	LD_LABEL_MAX = 40,
	LD_DESCRIPTION_MAX = 200,
	LD_VALUE_TEXT_MAX = 64,
	LD_HZ_MIN = 0.2,
	LD_HZ_MAX = 4,
	-- Column getters (all at once) get LD_COLUMNS_DEADLINE s when a heartbeat is built, each stream sampler
	-- LD_STREAM_DEADLINE s; past it the value is null (columns) or left out (streams). A `game.*` command's args at
	-- most RD_GAME_ARGS_MAX bytes of JSON.
	LD_COLUMNS_DEADLINE = 0.25,
	LD_STREAM_DEADLINE = 0.1,
	RD_GAME_ARGS_MAX = 2048,

	-- 0.6.0 REMOTE EXEC (plans/37 "Contract v2"; src/server/RemoteExec.luau, op `exec`). A request is signed text
	-- "tt1exec2\n<id>\n<j>\n<h>\n<exp>\n<engine>\n<timeout>\n<rules>" (Signing.execCanonical), by a main key of the
	-- loaded key asset only; the kernel refuses it unless the signed settings' backend.exec.enabled is true, this
	-- server's rules are in backend.exec.rules (default EXEC_DEFAULT_RULES) and equal the signed rules. exp may be at most EXEC_EXP_SKEW s in the past and EXEC_EXP_AHEAD s ahead; the last
	-- EXEC_REPLAY_IDS ids are refused again; one run at a time, EXEC_PER_MINUTE a minute. Bytecode at most
	-- EXEC_BYTECODE_MAX bytes, run by the vendored Fiu VM with an interrupt budget (EXEC_INTERRUPTS, the wall clock
	-- checked every EXEC_CLOCK_EVERY interrupts) and a deadline of `timeout` s (EXEC_TIMEOUT_DEFAULT, at most
	-- EXEC_TIMEOUT_MAX). The answer: output at most EXEC_OUTPUT_LINES lines / EXEC_OUTPUT_BYTES, returns at most
	-- EXEC_RETURNS_BYTES (plain values EXEC_PLAIN_DEPTH deep, EXEC_PLAIN_KEYS keys a table), the whole answer at most
	-- EXEC_RESULT_MAX bytes of JSON.
	EXEC_DEFAULT_RULES = { "dev" },
	EXEC_EXP_SKEW = 30,
	EXEC_EXP_AHEAD = 180, -- v2 (was 600)
	EXEC_REPLAY_IDS = 256,
	EXEC_PER_MINUTE = 6,
	EXEC_BYTECODE_MAX = 65536,
	EXEC_INTERRUPTS = 5000000,
	EXEC_CLOCK_EVERY = 1000,
	EXEC_TIMEOUT_DEFAULT = 10,
	EXEC_TIMEOUT_MAX = 30,
	EXEC_OUTPUT_LINES = 2000,
	EXEC_OUTPUT_BYTES = 131072,
	EXEC_RETURNS_BYTES = 98304,
	EXEC_PLAIN_DEPTH = 6,
	EXEC_PLAIN_KEYS = 2000,
	EXEC_RESULT_MAX = 262144,
	-- Streams, while the remote debug poll runs: the built-in `positions` at LD_POSITIONS_HZ, the game's at their rate,
	-- posted to LD_STREAMS_PATH every LD_POST_SECONDS; a value at most LD_VALUE_MAX bytes of JSON (else dropped), a body
	-- at most LD_BODY_MAX (the oldest frames go). LD_FAILURES_MAX failed posts in a row end it; a 401/403/404 holds
	-- streams off LD_AUTH_HOLD s.
	LD_STREAMS_PATH = "/v1/fleet/streams",
	LD_POSITIONS_HZ = 2,
	LD_POST_SECONDS = 1,
	LD_VALUE_MAX = 16384,
	LD_BODY_MAX = 65536,
	LD_FAILURES_MAX = 3,
	LD_AUTH_HOLD = 300,
	-- Live map mode (`lm`: a heartbeat reply's lm = 1, or the wake { k = "lm" } on DEPLOY_TOPIC, at most one acted on
	-- per LD_LM_WAKE_GAP s): positions only, one frame every LM_INTERVAL s, until LM_IDLE_SECONDS pass without a reply
	-- saying lm (or watch).
	LM_INTERVAL = 3,
	LM_IDLE_SECONDS = 60,
	LD_LM_WAKE_GAP = 10,

	-- 0.5.3 DEBUG BUNDLES (Bundle.luau): a failing server posts what happened to BUNDLE_PATH on the backend (the settings'
	-- backend key). A trigger (a critical alert, a generation that fails to start, Fallback moving players, /tt bundle)
	-- gets its id at once; the bundle goes BUNDLE_DELAY s later (triggers meanwhile join it). At most one per trigger code
	-- per BUNDLE_CODE_GAP s and BUNDLE_MAX per server, plus one from BindToClose, only when a failure fired in the last
	-- BUNDLE_CLOSE_WINDOW s. The JSON is cut to BUNDLE_BYTES (player logs first). It carries the last BUNDLE_LOG_LINES
	-- server log lines, BUNDLE_ALERTS alerts and BUNDLE_REPORTS swap reports, the players here and those who left in the
	-- last BUNDLE_LEFT_SECONDS, and client logs: at most BUNDLE_PLAYERS_MAX present clients asked at once (waiting
	-- BUNDLE_LOGS_TIMEOUT s, BUNDLE_CLOSE_LOGS_TIMEOUT when closing; BUNDLE_PLAYER_LINES each), and for the others the
	-- BUNDLE_CLIENT_LINES newest error lines their client sent. No answer, 429 and 5xx are retried after
	-- BUNDLE_RETRY_DELAYS; a 404 stops bundles for the server's lifetime.
	BUNDLE_PATH = "/v1/fleet/bundle",
	BUNDLE_DELAY = 3,
	BUNDLE_CODE_GAP = 60,
	BUNDLE_MAX = 10,
	BUNDLE_CLOSE_WINDOW = 600,
	BUNDLE_BYTES = 200000,
	BUNDLE_LOG_LINES = 300,
	BUNDLE_ALERTS = 10,
	BUNDLE_REPORTS = 10,
	BUNDLE_LEFT_SECONDS = 600,
	BUNDLE_PLAYERS_MAX = 20,
	BUNDLE_LOGS_TIMEOUT = 5,
	BUNDLE_CLOSE_LOGS_TIMEOUT = 2,
	BUNDLE_PLAYER_LINES = 150,
	BUNDLE_CLIENT_LINES = 30,
	BUNDLE_RETRY_DELAYS = { 2, 5 },

	-- 0.5.14 SOFT SHUTDOWN (SoftShutdown.luau; plans/01 "Soft shutdown"): an owner-signed order { k = "ss", pv, by, t, n }
	-- on DEPLOY_TOPIC moves the players of public servers older than place version pv into new public servers through a
	-- reserved lobby, with their session state. Orders more than SS_ORDER_MAX_AGE s from now are dropped. A draining
	-- server waits 0..SS_JITTER s, shows SS_NOTICE_TEXT for SS_NOTICE s, gives each save handler SS_SAVE_TIMEOUT s, retries
	-- players still here after SS_RETRY s (TELEPORT_TRIES times) and keeps moving joiners for SS_WINDOW s. The lobby waits
	-- SS_LOBBY_WAIT s after its first arrival. Stored states (DataStore SS_STORE, key "u<UserId>") are restored only
	-- within SS_STATE_TTL s; a restore waits SS_RESTORE_WAIT s at most for the game's handler. SS_MAX_BYTES: the stored
	-- (Base64) state's cap, under the DataStore's 4 MB per key. SS_STATE_TTL is short on purpose: a whole move takes
	-- under a minute, and an unclaimed entry could otherwise be restored later by a player who replays the nonce.
	SS_ORDER_MAX_AGE = 120,
	SS_JITTER = 3,
	SS_NOTICE = 10,
	SS_NOTICE_TEXT = "Servers are updating. Moving you to a new server...",
	SS_SAVE_TIMEOUT = 5,
	SS_RETRY = 10,
	SS_WINDOW = 60,
	SS_LOBBY_WAIT = 5,
	SS_STORE = "TypeTorchSoftShutdown",
	SS_STATE_TTL = 180,
	SS_RESTORE_WAIT = 60,
	SS_MAX_BYTES = 3000000,

}
