# openshift4-aws-rhcos-ami-import

Imports a Red Hat CoreOS (RHCOS) VMDK into AWS as an AMI.

# 1. Create the IAM role

```console
./create-role.sh <s3-bucket>
```

Works in every AWS partition: the partition is detected from your caller
identity ARN (`aws`, `aws-us-gov`, `aws-cn`, `aws-iso`, `aws-iso-b`, ...) and
substituted into the generated policy. In ISO regions, set `AWS_CA_BUNDLE` to
the region CA PEM first.

Preview the commands and the generated policy without AWS credentials:
`DRY_RUN=1 ./create-role.sh <s3-bucket>` (or `--dry-run`).

# 2. Create the AMI

Settings come from environment variables and can be overridden with flags:

| Setting | Env var | Flag | Default |
|---|---|---|---|
| RHCOS version (required) | RHCOS_VERSION | `--version` | none |
| S3 bucket (required) | S3_BUCKET | `--bucket` | none |
| Working directory | RHCOS_TMP | `--tmp` | /tmp |
| EBS volume type | STORAGE_CLASS | `--storage-class` | gp3 |
| AMI name | AMI_NAME | `--name` | rhcos-\<version\>-x86_64-aws.x86_64 |

Progress goes to stderr and the AMI ID is the last line on stdout, so:

```console
rhcos_ami_id=$(./rhcos_ami.sh --version 4.20.13 --bucket my-bucket)
```

Disconnected use: copy `rhcos-<version>-x86_64-aws.x86_64.vmdk.gz` (or the
unpacked `.vmdk`) into the working directory first; the download and gunzip
steps are skipped when the file is already there.

Preview every aws/curl/gunzip command without AWS credentials or network
access: `--dry-run` (or `DRY_RUN=1`). Use `DEBUG=1` for shell tracing.
