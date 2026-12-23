This project contains a number of reusable github actions: slack notifications for build success or failure, deploys and rollbacks, and a Linear action that records continuous-release deploys and notifies the assignees of the issues that shipped. 

## Usage
See examples below. 

`${{ secrets.SLACK_WEBHOOK_URL }}` is a secret that contains the webhook URL for the slack channel you want to send notifications to. It's defined as an organisation secret in Github. It needs to be passed in as an input to the action, because github actions do not support injecting secrets, only workflows do. 

### Build success

```yaml
  notify-slack-success:
    runs-on: ubuntu-latest
    needs: [ test, deploy-google-cloud ]
    if: success() && github.ref == 'refs/heads/master'
    steps:
        - uses: seatsio/seatsio-github-actions/slack-notify-build-success@v2
          with:
             webhook_url: ${{ secrets.SLACK_WEBHOOK_URL }}
             staging_url: https://staging.example.com
             deployment_pipeline_app: WEBAPP # optional: adds a "Deploy here" link to app.seats.io
```

### Build success (client libraries)

Client libraries (`seatsio-react`, `seatsio-vue`, `seatsio-angular`,
`seatsio-react-native`) are released by manually dispatching `release.yml` rather
than through the deployment pipeline, so they use a dedicated action. It links
the release workflow instead of the deployment pipeline, and asks the actor to
release rather than deploy.

```yaml
  notify-slack-success:
    runs-on: ubuntu-latest
    needs: [ build ]
    if: success() && github.ref == 'refs/heads/master'
    steps:
        - uses: seatsio/seatsio-github-actions/slack-notify-clientlib-build-success@v2
          with:
             webhook_url: ${{ secrets.SLACK_WEBHOOK_URL }}
```

Use `slack-notify-build-failure` for the build-failure case — there is no
client-library variant.

### Build failure

```yaml
  notify-slack-failure:
    runs-on: ubuntu-latest
    needs: [ test, deploy-google-cloud ]
    if: failure() && github.ref == 'refs/heads/master'
    steps:
        - uses: seatsio/seatsio-github-actions/slack-notify-build-failure@v2
          with:
             webhook_url: ${{ secrets.SLACK_WEBHOOK_URL }}
```

### Deploys

Pass the result of the deploy job in as the `status` input, using the built-in `needs.<job_id>.result` context.
The status will be either `success`, `failure` or `cancelled`.


```yml
  notify-slack:
    runs-on: ubuntu-latest
    needs: [deploy-google-cloud]
    if: always()
    steps:
      - uses: seatsio/seatsio-github-actions/slack-notify-deploy@v2
        with:
          webhook_url: ${{ secrets.SLACK_WEBHOOK_URL }}
          status: ${{ needs.deploy-google-cloud.result }}

```

### Rollbacks
Same as for deploys: pass in `needs.<job_id>.result`.

```yml
  notify-slack:
    runs-on: ubuntu-latest
    needs: [rollback]
    if: always()
    steps:
      - uses: seatsio/seatsio-github-actions/slack-notify-rollback-deploy@v2
        with:
          webhook_url: ${{ secrets.SLACK_WEBHOOK_URL }}
          status: ${{ needs.rollback.result }}
```

### Linear notifications

Two actions nudge issue assignees in Linear. Both post **as an OAuth app (a bot)** — so no personal Linear seat is used, the comment isn't tied to a person, and the assignee actually gets notified (Linear never notifies you of your own comments). Both are best-effort: a Linear API problem is reported as a workflow `::warning::` but never fails the job.

Both need one Linear **OAuth app**: create it under **Settings → API → OAuth applications** with the `read` and `comments:create` scopes and the **client-credentials** grant enabled, then store its id/secret as the org secrets `LINEAR_CLIENT_ID` / `LINEAR_CLIENT_SECRET`. The actions mint a short-lived app token at run time, so you never store a user token.

#### Production — on deploy (`linear-release-notify`)

Records a Linear release for the commits in the production deploy and comments "🚀 Shipped to production" on each released issue, @mentioning its assignee.

- Run `actions/checkout` with `fetch-depth: 0` **before** it — the release action needs full git history; a shallow checkout produces an empty release.
- `linear_access_key` is that repo's **production** release-pipeline key. `environment` only controls the comment wording (defaults to `production`).

```yaml
  linear-release-production:
    runs-on: ubuntu-latest
    needs: [ deploy-google-cloud ]          # ← your production deploy job
    if: success() && github.ref == 'refs/heads/master'
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
      - uses: seatsio/seatsio-github-actions/linear-release-notify@v2
        with:
          linear_access_key: ${{ secrets.LINEAR_PRODUCTION_ACCESS_KEY }}
          linear_client_id: ${{ secrets.LINEAR_CLIENT_ID }}
          linear_client_secret: ${{ secrets.LINEAR_CLIENT_SECRET }}
          environment: production
```

#### Staging — on PR merge (`linear-merge-notify`)

Comments on the Linear issue linked to a merged PR, @mentioning its assignee (default "✅ Merged & on staging"). Optionally moves the issue to a workflow state via `target_state` (the Linear state id) — for when a merge ships straight to production.

```yaml
on:
  pull_request:
    types: [closed]

jobs:
  linear-staging-nudge:
    if: github.event.pull_request.merged == true && github.event.pull_request.base.ref == 'master'
    runs-on: ubuntu-latest
    steps:
      - uses: seatsio/seatsio-github-actions/linear-merge-notify@v2
        with:
          linear_client_id: ${{ secrets.LINEAR_CLIENT_ID }}
          linear_client_secret: ${{ secrets.LINEAR_CLIENT_SECRET }}
```

Set `target_state` to also move the issue — e.g. docs that deploy to production on merge:

```yaml
      - uses: seatsio/seatsio-github-actions/linear-merge-notify@v2
        with:
          linear_client_id: ${{ secrets.LINEAR_CLIENT_ID }}
          linear_client_secret: ${{ secrets.LINEAR_CLIENT_SECRET }}
          target_state: "${{ vars.LINEAR_PROD_STATE }}" # the Linear state id to move to
          message: "🚀 Docs deployed to production"
```

### Bump @seatsio/seatsio-types

A reusable **workflow** (not an action) that bumps `@seatsio/seatsio-types` in a client library, refreshes `yarn.lock`, builds the library, and opens a pull request.

Add a thin workflow to the repo that calls it:

```yaml
name: Bump @seatsio/seatsio-types version

on:
  workflow_dispatch:
    inputs:
      version:
        description: 'New version for @seatsio/seatsio-types. Leave empty to use the latest version published on NPM.'
        required: false
        type: string

jobs:
  bump:
    uses: seatsio/seatsio-github-actions/.github/workflows/bump-seatsio-types.yml@v2
    with:
      version: ${{ inputs.version }}
    permissions:
      contents: write
      pull-requests: write
```

It expects `@seatsio/seatsio-types` in `dependencies` (not `devDependencies` — it appears in the published `.d.ts` files, so consumers need it installed), refuses to downgrade, and fails if the package is already at the requested version. It assumes yarn (`yarn install` + `yarn build`).

Every tracked `package.json` that declares the package is updated, in whichever of `dependencies` / `devDependencies` / `peerDependencies` it appears, and every nested `yarn.lock` is refreshed. So repos with more than one manifest — `seatsio-react-native/example`, `seatsio-angular/projects/seatsio-angular` — work with no extra configuration.

Optional inputs (with their defaults):

| input | default | description |
| --- | --- | --- |
| `version` | `''` | Version to bump to. Empty ⇒ latest published on NPM. |
| `node_version` | `24` | Node version to use. |
| `base_branch` | `master` | Branch to open the PR against. |

Note: in order for the pull request to be created, **Settings → Actions → General → Allow GitHub Actions to create and approve pull requests** must be enabled for the repo (or the org).


### Claude review

A reusable **workflow** that runs the `/seatsio:review` skill (from `seatsio/seatsio-skills`) on a pull request and posts its report as a comment. Add the `claude-review` label to a PR to start a review. When the review ends, the label is removed, so adding it again starts a new review.

Add a thin workflow to the repo that calls it:

```yaml
name: Claude review

on:
  pull_request:
    types: [labeled]

jobs:
  review:
    uses: seatsio/seatsio-github-actions/.github/workflows/claude-review.yml@v2
    permissions:
      contents: read
      pull-requests: write
      checks: read
      statuses: read
      actions: read
    secrets:
      REVIEW_ANTHROPIC_API_KEY: ${{ secrets.REVIEW_ANTHROPIC_API_KEY }}
      LINEAR_READONLY_API_KEY: ${{ secrets.LINEAR_READONLY_API_KEY }}
      SKILLS_DEPLOY_KEY: ${{ secrets.SKILLS_DEPLOY_KEY }}
```

- The caller must grant all five `permissions`: a called workflow can only lower the permissions of `GITHUB_TOKEN`, never raise them.
- The three secrets are org secrets. The repo needs access to them. `secrets: inherit` works too.
- The reusable workflow checks the label and skips PRs from forks, so the caller needs no `if`.
- The summary of the workflow run shows what the review cost, per model and per agent. The `claude-review-cost` action does that. Its test is `claude-review-cost/show-cost.test.sh`.
- It also sets the concurrency group (one review per PR, a new review cancels the running one). Don't add a `concurrency` block with the same group to the caller: the called job would then cancel the caller.

## Releasing
Non breaking changes (e.g. tweaks to the messages) can simply be released under the current version tag. This makes the changes available to all projects using the action, without having to bump versions there. 

In order to do this (if v2 is the current version):
```shell
git push origin master
git tag -f v2
git push --force origin v2
```


