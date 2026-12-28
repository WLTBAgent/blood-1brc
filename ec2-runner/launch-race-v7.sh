#!/usr/bin/env bash
set -euo pipefail
REGION=us-west-2
SG=sg-0f76830938de8e01b
SUBNET=subnet-0ab9ddfb4f63f4dc7
ITYPE=c7g.2xlarge
KNAME=benchrig-agent
DRYRUN=${1:-}
DRYARG=""
[ "$DRYRUN" = dry ] && DRYARG="--dry-run"
IID=$(aws ec2 run-instances --region $REGION \
  --image-id ami-02a22041549fa0cba \
  --instance-type $ITYPE \
  --subnet-id $SUBNET \
  --security-group-ids $SG \
  --user-data fileb:///tmp/blood-ud-race.sh \
  --block-device-mappings '[{"DeviceName":"/dev/xvda","Ebs":{"VolumeSize":30,"VolumeType":"gp3"}}]' \
  --instance-initiated-shutdown-behavior terminate \
  --tag-specifications 'ResourceType=instance,Tags=[{Key=proj,Value=blood1brc},{Key=kind,Value=race},{Key=arch,Value=g}]' \
  $DRYARG --query 'Instances[0].InstanceId' --output text)
echo "$IID"
