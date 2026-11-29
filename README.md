# booklist – SWDV 460

Jordan Rashid · Maryville University · SWDV 460 1W 26-FA2

A small C++ program that reads an XML book catalog with the Apache Xerces-C++
library and prints every book title. It is built with GCC and a Makefile, and
Jenkins builds it automatically on the course's AWS Windows instance.

## Files

| File | Purpose |
|------|---------|
| `booklist.cpp` | The program |
| `Makefile` | Builds `booklist` (`make`), runs it (`make run`), cleans up (`make clean`) |
| `catalog.xml` | Sample book catalog (12 books) |
| `build-aws-lab.sh` | AWS CLI script that builds the lab VPC, subnets, security group and EC2 instances |
| `jenkins/install-jenkins.ps1` | Installs Java 21, Git, the Cygwin build packages and Jenkins LTS on the Windows instance |
| `jenkins/open-jenkins-port.sh` | Opens TCP 8080 on the lab security group for my IP, the instructor and GitHub webhooks |

## Build locally

```bash
make          # compile and link
make run      # ./booklist catalog.xml
make clean    # remove booklist.o and booklist
```

Requires g++, make and the Xerces-C++ development package
(`xerces-c-devel` on RHEL, `libxerces-c-dev` on Ubuntu, `libxerces-c-devel` in Cygwin).

## Continuous integration with Jenkins

Jenkins runs on the public Windows Server 2016 instance (`lab2-windows`) on port 8080.
Both jobs are freestyle projects that clone this repository (branch `main`) and
build it with the Makefile through Cygwin:

```bat
set CHERE_INVOKING=1
C:\cygwin64\bin\bash.exe -lc "make clean && make && make run"
```

| Job | Trigger |
|-----|---------|
| `SWDV 460 Manual - Jordan Rashid` | Started by hand with **Build Now** |
| `SWDV 460 Automated - Jordan Rashid` | Started by a GitHub webhook on every push to this repo |

The webhook (repo **Settings → Webhooks**) posts push events to
`http://<Windows public IP>:8080/github-webhook/`.
