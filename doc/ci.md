# CI for lucee-nix projects

The short version: **put everything in `checks`, and point CI at it.**

```nix
checks = pkgs.mkLuceeChecks {
  src = ./.;
  name = project.name;
  image = dockerImage;
};
```

```bash
nix flake check -L
```

That one command is the whole pipeline. Developers get the same verdict locally
that CI gets, and CI needs no bespoke steps that only exist in one vendor's YAML.

`mkLuceeChecks` gives you a formatting check and `image-health`, the image boot
test described below. The image itself is not repeated as a check — CI should
build `packages.*` alongside `checks.*`, and `image-health` depends on it anyway.

## What a health check can and cannot cover

The instinct is to reproduce production: run the container with real database
credentials and wait for `docker inspect` to report `healthy`. That does not work
inside a Nix build, and it is worth being precise about why, because the
constraint is not arbitrary.

A Nix build sandbox has **no network** and **no secrets**. So a build-time check
cannot reach a database, full stop. Trying to force it — `__noChroot`, impure
derivations, credentials read from a host path — trades away the property that
makes the check worth having: that its result is a pure function of its inputs,
cacheable, and identical on every machine.

Split the concerns instead:

| | Covered by | Runs where |
| --- | --- | --- |
| image boots, Tomcat starts, Lucee compiles and serves CFML, extensions deploy, runtime user can read its own state | `mkLuceeImageTest` | build time, every commit, hermetic |
| the database is reachable and the app bootstraps against it | `health-check.sh --readiness` / the container `HEALTHCHECK` | deploy time, against a host with network reach |

The first tier is the one that catches regressions you introduced. The second is
mostly an environment assertion — it tells you the database is up and the
credentials are right, which is a deployment property, not a property of the
commit. Running it in CI also means CI needs production credentials, which is a
meaningful cost for what it buys.

`mkLuceeImageTest` probes `/health/`, which every image deploys as its own Tomcat
context with no `Application.cfc` in its lookup chain. It therefore answers even
with no database in sight. See [Liveness vs. readiness](../README.md#liveness-vs-readiness).

## Gradient

[Gradient](https://github.com/wavelens/gradient) evaluates a wildcard over your
flake outputs and builds the resulting derivations. A build task has no
bespoke steps and no build secrets — which is precisely why the
`checks`-shaped pipeline above fits it without adaptation.

The default wildcard is `packages.<system>.*`, which does **not** include
`checks` — so by default the health test never runs. Point Gradient at the checks
as well:

```nix
{
  wildcard = "checks.x86_64-linux.*";
}
```

Building both `packages.*` and `checks.*` is the intended setup: the packages
wildcard covers the image and any other artifacts, the checks wildcard covers
formatting and the boot test. `image-health` depends on the image regardless, so
it is never skipped.

A build task cannot push to a container registry (no secrets, no steps). If you
rely on that, either keep a minimal publishing job elsewhere, or consume the
image from Gradient's own binary cache via its deployment module.

### Scheduled updates (Gradient 2.1)

> Requires Gradient 2.1 (exec jobs). nix-infra runs 2.0.1, so nothing below
> is deployed yet. The `passthru.gradient` fields and the task options are
> taken from the `v2.1.0-rc.1` docs and should be rechecked against the
> release.

lucee-nix exposes its updaters as flake apps, `apps.<system>.update-lucee`
and `apps.<system>.update-masa` (see [Updating](updating.md)). Both carry
`passthru.gradient` (`network = true`, a timeout and a guest sized for a
Maven fetch), which turns them into exec jobs: Gradient runs them in a fresh
VM with network and the checkout in `/work`. The app then:

1. runs the updater on `/work`; no diff ends the job with exit 0,
2. runs `gradient build --no-link 'checks.x86_64-linux.*'` and
   `gradient build` of every new pin (`legacyPackages.x86_64-linux.lucee-jars.<attr>`
   or `legacyPackages.x86_64-linux.masa.<attr>`) on the CI workers, which
   build the uncommitted tree,
3. only if all of that passed, opens or updates a PR with
   `gradient pr open --branch update/lucee` (or `update/masa`) limited to the
   pin files.

A failing build ends the job non-zero before the PR step, so the failure shows
on the Gradient task instead of as a broken PR. The PR itself is then built by
the normal push-triggered task, `image-health` included. The push task's
`checks.*,packages.*` wildcard does not match `apps`, so pushes never start the
updaters.

What nix-infra needs (documented here, not applied):

- Gradient 2.1 deployed. 2.1 renames `integrations` to
  `git_host_connections`; the whole org file needs migrating.
- An exec worker on a KVM host: `services.gradient.worker.capabilities.exec = true`,
  `exec.subnet.v4`, `exec.allow.network = true`, and `enable_exec = true` on
  that worker's registration.
- A `build-request` task on the project: `gradient build` inside the job
  submits build requests and the worker evaluates them as that task.
- A second task file, `projects/lucee-nix-update.nix`:

  ```nix
  {
    repository = "git@github.com:emotions-ch/lucee-nix.git";
    wildcard = "apps.x86_64-linux.update-*";
    exec_enabled = true;
    triggers = [ { type = "time"; config.cron = "0 0 3 * * 1"; } ];
    actions = [ { name = "update-pr"; type = "open_pr"; config.git_host_connection = "github-emotions"; } ];
  }
  ```

  The `open_pr` action is required even though the app calls
  `gradient pr open` itself: it names the Git host connection the PR goes
  through.

Notes:

- `update-masa` works without a GitHub token. To lift the 60 requests/hour
  limit, add a project secret `github-token` and list it in the app's
  `passthru.gradient.secrets`; the script reads `GRADIENT_SECRET_GITHUB_TOKEN`.
  A listed secret that does not exist fails the job before it starts, so it
  is not listed by default.
- `flake.lock` bumps can use Gradient's built-in input tracking
  (`flake_input_overrides` with `keep_url = true` plus an `open_pr` action),
  but it must not track `nixpkgs-lucee-build`: a new Maven from that input
  invalidates every `mvnDepsHash`, which fails only as an offline build error.

## GitHub Actions

```yaml
- uses: cachix/install-nix-action@v24
- run: nix flake check -L
```

Two caveats specific to hosted runners:

- `mkLuceeImageTest` needs `/dev/kvm`. `mkLuceeDockerImage` no longer does — the
  build-time warmup runs under `proot`, not in a VM — so a runner can build your
  image and still fail to run the test. If you land on one without `/dev/kvm`, set
  `requireKvm = false` and accept slow TCG emulation.
- If your database is on a private network, a hosted runner cannot reach it —
  which is the usual reason the old "run the container against the real database"
  step was quietly broken. The hermetic test has no such problem.
