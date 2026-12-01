# Self-hosted portfolio

The site (`voldermort.co.zw`) runs on the dryback server next to the ZFA,
SheTradesFX and Glitch sites, deployed the same way. This is the runbook; the
server pieces live in `deploy/server/`.

```
push to main
  └─ GitHub Actions (GitHub-hosted runner, .github/workflows/deploy.yml)
       1. tsc --noEmit (the Next build itself ignores type errors)
       2. docker build
       3. smoke test the image: pages, a blog post, static JS, the chat route
       4. docker save + stack.yml + site.env → tar.gz → ssh (deploy-only key)
  └─ server: ~/portfolio/bin/ci-entry  (forced command, nothing else allowed)
       5. docker load, docker stack deploy (start-first, healthchecked)
       6. wait until every replica is healthy on the new image
       7. check the new commit answers on the port and through nginx
       8. any failure → Swarm rolls back (or ci-entry does) → job goes red

Cloudflare (TLS) → nginx :80 or :443 (voldermort vhost) → 127.0.0.1:3300 site (2 replicas)
```

## Where things are

| What | Where |
| --- | --- |
| Stack / service | `portfolio` / `portfolio_web`, port 3300 |
| Deploy script | `~/portfolio/bin/ci-entry` (source: `deploy/server/ci-entry.sh`) |
| Deploy log | `~/portfolio/deploy.log`; releases in `~/portfolio/site/releases.log` |
| Runtime settings | `~/portfolio/site/site.env` (mode 600), rewritten by every deploy |
| Stack file per release | `~/portfolio/site/stack.<sha>.yml` |
| nginx vhost | `/etc/nginx/sites-available/voldermort` (source: `deploy/server/nginx-voldermort.conf`) |
| Origin certificate | `/etc/nginx/voldermort-origin/` (self-signed, for Cloudflare Full mode) |
| Images kept | newest 5 (`docker image ls portfolio`), plus whatever is running and Swarm's previous |
| Health | `GET /api/health` returns `{"ok":true,"sha":"<commit>"}` |

Port 3300 is in the edge firewall's drop list (`/usr/local/sbin/docker-edge-firewall`),
so only nginx reaches it. Deploys share `~/frontends/.lock` with the ZFA,
SheTradesFX and Glitch deploys, so two never run at once on the shared CPUs.

## Settings (GitHub → Settings → Environments → Production)

| Name | Kind | Required | Value |
| --- | --- | --- | --- |
| `DEPLOY_HOST`, `DEPLOY_USER` | variable | yes | `89.167.15.188`, `tyrone` |
| `DEPLOY_SSH_KEY` | secret | yes | private half of the deploy key |
| `DEPLOY_KNOWN_HOSTS` | secret | yes | `ssh-keyscan 89.167.15.188` output |
| `OPENAI_API_KEY` | secret | no (Nagini runs in mock mode without it) | OpenAI key |
| `OPENAI_MODEL`, `OPENAI_MAX_TOKENS`, `OPENAI_TEMPERATURE` | variable | no (code defaults) | |

The OpenAI values are read at request time, not baked into the image. The
workflow writes them to `site.env` in the release bundle and the stack loads
that file, so a new value needs a new deploy (re-run the workflow). A
`redeploy_sha` keeps whatever `site.env` is on the server.

## Everyday operations

**Deploy:** push to `main`. A green run means the new commit is live on every
replica.

**Put back an earlier release** (image still on the server):
Actions → "Deploy portfolio (own server)" → Run workflow → `redeploy_sha` =
the full commit SHA. Or on the server:

```sh
SSH_ORIGINAL_COMMAND="redeploy site <sha>" ~/portfolio/bin/ci-entry
SSH_ORIGINAL_COMMAND="rollback site" ~/portfolio/bin/ci-entry   # Swarm's previous version
SSH_ORIGINAL_COMMAND="status site" ~/portfolio/bin/ci-entry
```

**A deploy failed:** the old version is still serving. Read the job log and
`~/portfolio/deploy.log`.

## Rebuilding the server side from scratch

1. `scp deploy/server/ci-entry.sh tyrone@SERVER:portfolio/bin/ci-entry && chmod 755`
2. `scp deploy/server/{install-root.sh,nginx-voldermort.conf} tyrone@SERVER:portfolio/`
   then `sudo bash ~/portfolio/install-root.sh` (firewall, origin certificate,
   vhost, nginx reload).
3. New deploy key: `ssh-keygen -t ed25519 -N '' -C github-actions-portfolio -f k`,
   append `command="/home/tyrone/portfolio/bin/ci-entry",restrict <k.pub>` to
   `~/.ssh/authorized_keys`, then
   `gh secret set DEPLOY_SSH_KEY --env Production -R IamTyrone/My-Portfolio < k` and
   `ssh-keyscan 89.167.15.188 | gh secret set DEPLOY_KNOWN_HOSTS --env Production -R IamTyrone/My-Portfolio`.
4. Re-run the workflow.

## DNS (Cloudflare)

`voldermort.co.zw` and `www` are proxied A records to `89.167.15.188`. `www`
answers with a 308 to the bare domain. SSL mode Flexible or Full both work;
Full strict does not (the origin certificate is self-signed).
