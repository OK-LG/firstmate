# Live lab transcript: fm-send under real tmux contention (2026-12-05, UTC)
Lab: marked lab home (bin/fm-lab-home.sh create), private tmux server via TMUX_TMPDIR=$LAB/tmux.
Worker panes: real tmux windows sess:fm-t1 and sess:fm-ff running a stand-in process named `claude` (`exec -a claude cat`) that echoes typed text.
Contention: the lab tmux server was frozen with SIGSTOP (every tmux client call blocks), then resumed with SIGCONT.

| run | action | exit | wall time | stdout | stderr notice |
|-----|--------|------|-----------|--------|---------------|
| live2 | steer t1, server running | 0 | 5.2 s | empty | none (doorbell landed) |
| live3 | steer t1, server frozen | 0 | 17.7 s | empty | ring-pending, follow-up ring retries with backoff |
| live4 | second steer t1, still frozen | 0 | 2.6 s | empty | ring-pending (coalesced, .ring-wanted left) |
| (thaw) | SIGCONT | - | doorbell in pane 0 s after thaw; second coalesced round rang; ring lock released; no ringer left | | |
| live5 | fire-and-forget to fm-domain, frozen, BUT target window absent (tester setup error) | 0 | 18.0 s | empty | ring-pending; not used as evidence of delivery |
| live6 | fire-and-forget to fm-domain, frozen 38 s, no config/wait-no-turns | 0 | 18.2 s | empty | ring-pending, follow-up ring retries with backoff (no watcher claim) |
| (thaw) | SIGCONT | - | doorbell in fm-ff pane 17 s after thaw | | |
Records 003.msg/004.msg (t1) and 002.msg (domain) were committed before each send returned.
