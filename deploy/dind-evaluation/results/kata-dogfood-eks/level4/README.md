# Kata on dogfood EKS: Level 4 smoke test

- **Run date:** 2026-12-11
- **Purpose:** smoke test of the Level 4 driver (checks 21 to 24) before the
  AWS re-runs. Dogfood isn't the Level 4 test setup (that is a throwaway
  Coder v2.39.6 per cluster), so these results describe dogfood's
  `coder-kata` template, not a candidate option.
- **Coder:** dogfood, server `v2.40.1-devel+934a2af4a9`; CLI
  `v2.40.1-devel+534de3fd46`, run from another dogfood workspace (outside
  the target workspace, not outside the cluster).
- **Workspace:** one throwaway `coder-kata` workspace (template version
  `914c545`, parameter defaults), deleted after the run.
- **Template changes:** none.
- **Raw output:** [`level4.jsonl`](level4.jsonl) (one line per check),
  [`summary.txt`](summary.txt), the suite's [`results.jsonl`](results.jsonl)
  and [`security-shape.txt`](security-shape.txt) from check 21, and every
  step's output in [`raw/`](raw/). IP addresses and the owner name are
  redacted.

## Result

| # | Check | Result | Detail |
|---|---|---|---|
| | `coder ping` | relayed | DERP relay, not direct (p2p) |
| 21 | `coder-ssh-suite` | pass | 20 of 20 over `coder ssh`, as user `coder` (uid 1000). kind and the devcontainer CLI were already in the image; the driver added kind to `~/.local/bin` because it isn't on `PATH` in a non-interactive `coder ssh` session. |
| 22 | `devcontainer-subagent` | pass | The template defines a dev container for `coder/coder`, stopped by default. The driver started it through the agent's recreate API; the sub-agent connected after 381 s (most of it the image build), and `coder ssh <workspace>.coder` worked. |
| 23 | `coder-port-forward` | pass | nginx on port 8080 in the workspace; `curl` through `coder port-forward --tcp` returned the nginx page. |
| 24 | `restart-persistence` | fail | After `coder stop` and `coder start` (CLI 37 s, agent ready 97 s after start), Docker works and the named volume and its file are still there, but the pulled image is gone. The image in use by the dev container stayed (2 images left of 6), so unused images seem to be removed at start. The template source wasn't readable, so the cause isn't confirmed. |

The workspace-context record in `results.jsonl` shows `coder: true`,
template `coder-kata`, agent `dev`.

## Driver fixes found by this run

- With a dev container sub-agent present, `coder ssh <workspace>` and
  `coder port-forward <workspace>` fail with "multiple agents found". The
  driver now names the main agent.
- Check 24 read the volume with the image it was checking, so a lost image
  looked like a lost volume. It now reads the volume with a separate image.
