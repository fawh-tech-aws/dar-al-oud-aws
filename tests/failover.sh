#!/bin/bash
# Ramadan night replay: x10 load, then stop one server while customers keep shopping.
source ~/fawh.env
nohup bash -c 'while true; do echo "$(date +%T) $(curl -s -o /tmp/h -w %{http_code} --max-time 3 https://'$CF_DOMAIN'/health) $(grep -o "ip-[0-9-]*" /tmp/h)"; sleep 1; done' > ~/monitor.log 2>&1 &
nohup python3 tests/load.py https://$CF_DOMAIN/ 600 30 > ~/load.log 2>&1 &
sleep 120
VICTIM=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names fawh-asg --query 'AutoScalingGroups[0].Instances[0].InstanceId' --output text)
echo "Stopping $VICTIM at $(date +%T)"; aws ec2 terminate-instances --instance-ids $VICTIM
