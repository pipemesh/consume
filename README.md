# pipemesh/consume

Fetches what the Pipemesh job that dispatched this run consumes
([DESIGN-V59 §7](https://pipemesh.io/docs)): every entry becomes the
variable the job's `consumes:` names — `APP: build/app` is `$APP` — and a
file entry lands where it does in a hosted job, in a folder of its own,
`.pipemesh-artifacts/<job>/<key>/` (DESIGN-V155 §3.3): a directory is the
folder, a file keeps its name inside it. `$APP` is that folder, or the
file in it (`.pipemesh-artifacts/build/app/app.zip`); an image's is
`ref@digest`.

```yaml
# pipemesh.yaml
sign:
  consumes: { APP: build/app }
  produces: { signed-app: file }
  delegate: { type: github_actions, params: { workflow: sign.yml } }
```

```yaml
# .github/workflows/sign.yml
on:
  workflow_dispatch:
    inputs:
      pipemesh_sha: { required: true }
      pipemesh_run: { required: true }
permissions: { id-token: write, contents: read }
jobs:
  sign:
    runs-on: macos-latest
    steps:
      - uses: pipemesh/consume@v1
      - run: ./scripts/sign-and-notarize.sh "$APP"
      - uses: actions/upload-artifact@v4
        with: { name: signed-app, path: dist/LocalSlack-signed.zip }
```

The run proves itself with its own GitHub OIDC token (hence `id-token:
write`); the `pipemesh_run` input only names the job run. `with: artifacts:`
narrows to some of the granted keys — a key the job's `consumes:` does not
list is refused.

- **Checked before it lands:** each archive is unpacked beside its folder
  and its digest compared with the one Pipemesh stored; one that differs
  fails the step and nothing lands. A directory's digest counts its files
  and its symbolic links.
- **Needs `zstd`** on the runner: Pipemesh's archives are zstd'd tars
  (DESIGN-V155 §3.7). GitHub's hosted runners have it; on your own,
  install it (`apt-get install zstd`, `brew install zstd`).
- **Needs** a Pipemesh instance from 2026-12 or later, which names each
  entry's folder; an older one fails the step, saying so.

## Pipemesh's registry

`registry-login: true` also logs the run in to Pipemesh's registry
(DESIGN-V142 §3), with a login for exactly what the job may reach: pull
on the images it consumes there, push on its `oci` keys' places
(`pipemesh/produce` with `place: true` says where).

```yaml
permissions: { id-token: write, contents: read }
steps:
  - id: pipemesh
    uses: pipemesh/consume@v1
    with:
      registry-login: true
  - run: docker run --rm "$APP" ./smoke-test   # $APP: an image the job consumes, ref@digest
```

- **With `docker` on the runner** it runs `docker login`, so docker,
  buildx, crane and Jib (which read Docker's config) pull and push.
- **Outputs** `registry` (the host), `registry-username` and
  `registry-password` (masked in the log) are for any other tool:
  `crane auth login "${{ steps.pipemesh.outputs.registry }}" -u … -p …`.
- **Only the run Pipemesh dispatched pushes:** a run of the workflow
  Pipemesh didn't dispatch (by hand, on another branch) gets a login
  that only pulls, and a warning saying why. The step waits up to two
  minutes for Pipemesh to match the run to its job, which a push needs;
  put `pipemesh_run` in the workflow's `run-name:`.
- **The login is valid 15 minutes,** minted when the step runs: put the
  step right before the pulls and pushes.
- **Needs** a Pipemesh instance with a registry of its own, and one that
  hands out registry logins to Actions runs (`POST
  /api/runtime/actions/images/credential`); others refuse the step.
