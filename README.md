# SWDV 460 – AWS + GCC + Jenkins + NexusOSS, fully automated

Jordan Rashid · SWDV 460 · Instructor: Joseph Gradecki

**Double-click `deploy.bat`.** That one command does the whole assignment and collects the proof for grading.

## What you do (first run only)

Only four things need you, because they involve your accounts or Windows security:

1. Click **Yes** on one Windows administrator prompt. It installs the AWS CLI, Git and the GitHub CLI if they are missing.
2. **Sign in to AWS** in the browser window that opens (`aws login`).
3. **Sign in to GitHub** in the browser window that opens. Enter the one-time code shown in the console.
4. Type **yes** to accept the Nexus Community Edition license when it is shown.

Everything else is automatic and takes about 30–60 minutes. Leave the PC alone for the last ~10 minutes, because the script takes real screenshots of windows on your screen.

## What deploy.bat does

| Step | Automated |
|---|---|
| Tools | Installs the AWS CLI v2 (2.32+), Git and the GitHub CLI if missing |
| Sign-ins | `aws login`, plus `gh auth login` with permission to manage webhooks |
| GitHub | Pushes this kit to `jordan-rashid/MU-DevOps-course-SWDV-460-1W-26-FA2`. It creates the repo if missing and offers to make it public if private. Secrets are never pushed |
| Settings | Detects your current public IP, generates the Jenkins and Nexus passwords, picks the largest free-tier instance types your account allows, and picks an availability zone that offers them |
| AWS | VPC with public and private subnets, Internet gateway, public route table (`0.0.0.0/0 → IGW`), security group (your IP + instructor IP only), two key pairs (saved to `keys\`), RHEL 9 instance, Windows Server 2016 instance with a 60 GB disk |
| RedHat | gcc/g++/make/libxml2, builds and runs the XML app, Jenkins with an admin user and both jobs, and the Nexus credentials + `NEXUS_URL` |
| Windows | Cygwin with gcc, and Nexus Repository as a service with an admin password and a raw repo `swdv460-raw` |
| Webhook | Opens Jenkins to GitHub's webhook servers and creates the push webhook. It also removes old webhooks left by earlier runs |
| Monitoring | Shows live progress from both servers and re-runs a failed setup once by itself |
| Proof | Runs the manual job, pushes a commit to fire the automated job (which uploads to Nexus), checks Nexus, and takes the screenshots (see below) |
| Access | Writes `ACCESS-INFO.md` with every IP, URL, user and password, including the Windows Administrator password |

## Proof folder (opens automatically at the end)

| Assignment part | Proof |
|---|---|
| AWS environment | `00-aws-environment.txt` (VPC, subnets, route tables, IGW, security group, instances, 60 GB disk, key pairs) |
| gcc on Linux | `01-linux-gcc-and-app.png`: a real screenshot of an SSH console running `verify-gcc.sh`. It also builds and runs xmlbooks with the makefile |
| Cygwin gcc on Windows | `02-windows-cygwin-gcc.png`: a real screenshot of a Remote Desktop session, where the gcc check opens at sign-in |
| Jenkins manual job | `11-…png`, `12-…console.png`, `03-…txt` |
| Jenkins GitHub-triggered job | `13-…png`, `14-…console.png` ("Started by GitHub push"), `15-…config.png`, `04-…txt` |
| GitHub integration | `05-github-webhook-deliveries.txt` |
| Nexus | `16-jenkins-nexus-credentials.png`, `17-nexus-swdv460-raw.png`, `18-nexus-artifacts-api.png`, `06-nexus-artifacts.txt` |

The browser screenshots come from a hidden Microsoft Edge that signs in to Jenkins and Nexus by itself.

## Other buttons

| File | What it does |
|---|---|
| `status.bat` | Shows server status and refreshes ACCESS-INFO.md |
| `proof.bat` | Runs the builds again and retakes every screenshot |
| `destroy.bat` | Deletes the AWS stack and the webhook, which stops all charges |

## Before grading

`INSTRUCTOR_IP` in `swdv460.config` is a **sample** address (203.0.113.10). Put the instructor's real IP there and run `deploy.bat` again. This only updates the security group; the servers keep running.

## Settings (`swdv460.config`, created automatically on the first run, never pushed, not in the zip)

| Setting | Default | Notes |
|---|---|---|
| `AWS_REGION` | us-east-2 | Your account's home region. Each run checks it can be used and finds an allowed one if not |
| `HOME_IP` | 107.204.84.53 | Replaced automatically with this PC's current public IP |
| `INSTRUCTOR_IP` | 203.0.113.10 | Sample; replace before grading |
| `INSTRUCTOR_NAME` | Joseph Gradecki | Shown in both job descriptions |
| `*_INSTANCE_TYPE` | auto | Windows prefers m7i-flex.large (8 GB) when your account's free tier includes it; Nexus needs ~4 GB |
| `*_ADMIN_PASSWORD` | generated | Keep them: re-runs must use the same passwords |
| `ACCEPT_NEXUS_EULA` | ask | Set it to `true` to skip the question |

## macOS / Linux

`./scripts/swdv460.sh deploy` builds the same AWS environment, but it doesn't install tools, push to GitHub, collect proof or take screenshots. The full automation is Windows-only.

## Layout

```
deploy.bat status.bat proof.bat destroy.bat   one-click entry points
scripts/swdv460.ps1, scripts/lib/*.ps1         Windows orchestration
scripts/swdv460.sh                             macOS/Linux deploy
infra/aws/swdv460-stack.yaml                   CloudFormation: network, security group, keys, instances
infra/linux/setup-redhat.sh, jenkins/          RedHat: gcc, app, Jenkins, jobs
infra/windows/setup-windows.ps1                Windows: Cygwin, Nexus
src/xmlbooks.cpp, Makefile, data/catalog.xml   the C++ XML app (libxml2) and makefile
```

## Troubleshooting

| Where | Log |
|---|---|
| Tool install | `%TEMP%\swdv460-install-tools.log` |
| RedHat setup | `/var/log/swdv460-setup.log` (status in `/var/lib/swdv460-status`) |
| Windows setup | `C:\swdv460\setup-windows.log` (status in `C:\swdv460\status.txt`) |
| Nexus | `C:\nexus\sonatype-work\nexus3\log\nexus.log` |

* **RDP asks for a password:** if Windows asks for it during the Remote Desktop screenshot, Credential Guard is blocking saved credentials. Type the password from ACCESS-INFO.md and run `proof.bat` again.
* **Costs:** the 60 GB Windows disk is over the free 30 GB, and AWS bills public IPv4 addresses beyond the free allowance. Run `destroy.bat` after grading.
