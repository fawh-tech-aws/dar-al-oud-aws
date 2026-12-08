#!/bin/bash
# Launch Template + ALB (secret-header lock) + Auto Scaling + CloudFront (S3 via OAC)
# + scaling policy + "Ramadan & seasons" schedule + CloudWatch alarms.
# Run in AWS CloudShell after 01_foundation_network_db.sh. Values come from ~/fawh.env.
source ~/fawh.env
S() { echo "export $1=\"$2\"" >> ~/fawh.env; export $1="$2"; echo "$1 saved"; }

# Launch Template: t3.micro, IMDSv2 required, no SSH key, app security group only
UD=$(base64 -w0 app/userdata.sh)
S LT_ID $(aws ec2 create-launch-template --launch-template-name fawh-lt --launch-template-data "{
  \"ImageId\":\"$AMI\",\"InstanceType\":\"t3.micro\",\"IamInstanceProfile\":{\"Name\":\"fawh-ec2-profile\"},
  \"NetworkInterfaces\":[{\"DeviceIndex\":0,\"AssociatePublicIpAddress\":true,\"Groups\":[\"$SG_APP\"]}],
  \"MetadataOptions\":{\"HttpTokens\":\"required\",\"HttpEndpoint\":\"enabled\"},\"UserData\":\"$UD\",
  \"TagSpecifications\":[{\"ResourceType\":\"instance\",\"Tags\":[{\"Key\":\"Name\",\"Value\":\"fawh-app\"},{\"Key\":\"Project\",\"Value\":\"fawh\"}]}]}" \
  --query LaunchTemplate.LaunchTemplateId --output text)

# Target group: /health every 10 s, 2 failures = out; 30 s connection draining
S TG_ARN $(aws elbv2 create-target-group --name fawh-tg --protocol HTTP --port 8000 --vpc-id $VPC_ID \
  --health-check-path /health --health-check-interval-seconds 10 --health-check-timeout-seconds 5 \
  --healthy-threshold-count 2 --unhealthy-threshold-count 2 --matcher HttpCode=200 \
  --query 'TargetGroups[0].TargetGroupArn' --output text)
aws elbv2 modify-target-group-attributes --target-group-arn $TG_ARN --attributes Key=deregistration_delay.timeout_seconds,Value=30

# ALB: default 403; forwards only requests carrying CloudFront's secret header (kept in Parameter Store)
S ALB_ARN $(aws elbv2 create-load-balancer --name fawh-alb --type application --scheme internet-facing \
  --subnets $PUB_A $PUB_B --security-groups $SG_ALB --query 'LoadBalancers[0].LoadBalancerArn' --output text)
S ALB_DNS $(aws elbv2 describe-load-balancers --load-balancer-arns $ALB_ARN --query 'LoadBalancers[0].DNSName' --output text)
CF_SECRET=$(openssl rand -hex 24)
aws ssm put-parameter --name /fawh/cf/origin_secret --type SecureString --value "$CF_SECRET" --overwrite >/dev/null
S LST_ARN $(aws elbv2 create-listener --load-balancer-arn $ALB_ARN --protocol HTTP --port 80 \
  --default-actions 'Type=fixed-response,FixedResponseConfig={StatusCode=403,ContentType=text/plain,MessageBody=Forbidden}' \
  --query 'Listeners[0].ListenerArn' --output text)
aws elbv2 create-rule --listener-arn $LST_ARN --priority 10 \
  --conditions "Field=http-header,HttpHeaderConfig={HttpHeaderName=X-Fawh-Origin,Values=[$CF_SECRET]}" \
  --actions Type=forward,TargetGroupArn=$TG_ARN

# Auto Scaling: 2-4 servers across two AZs, ELB health checks
aws autoscaling create-auto-scaling-group --auto-scaling-group-name fawh-asg \
  --launch-template "LaunchTemplateId=$LT_ID,Version=\$Latest" --min-size 2 --max-size 4 --desired-capacity 2 \
  --vpc-zone-identifier "$PUB_A,$PUB_B" --target-group-arns $TG_ARN \
  --health-check-type ELB --health-check-grace-period 120 --tags Key=Project,Value=fawh,PropagateAtLaunch=true

# CloudFront: HTTPS for customers, images from S3 through OAC, everything else to the ALB with the secret header
S OAC_ID $(aws cloudfront create-origin-access-control --origin-access-control-config \
  Name=fawh-oac,SigningProtocol=sigv4,SigningBehavior=always,OriginAccessControlOriginType=s3 --query 'OriginAccessControl.Id' --output text)
cat > /tmp/cf.json <<JSON
{"CallerReference":"fawh-$(date +%s)","Comment":"Dar Al-Oud store","Enabled":true,"PriceClass":"PriceClass_200",
 "Origins":{"Quantity":2,"Items":[
  {"Id":"alb","DomainName":"$ALB_DNS","CustomOriginConfig":{"HTTPPort":80,"HTTPSPort":443,"OriginProtocolPolicy":"http-only"},
   "CustomHeaders":{"Quantity":1,"Items":[{"HeaderName":"X-Fawh-Origin","HeaderValue":"$CF_SECRET"}]}},
  {"Id":"s3","DomainName":"$BUCKET.s3.us-east-1.amazonaws.com","S3OriginConfig":{"OriginAccessIdentity":""},"OriginAccessControlId":"$OAC_ID"}]},
 "DefaultCacheBehavior":{"TargetOriginId":"alb","ViewerProtocolPolicy":"redirect-to-https","Compress":true,
  "AllowedMethods":{"Quantity":7,"Items":["GET","HEAD","OPTIONS","PUT","POST","PATCH","DELETE"],"CachedMethods":{"Quantity":2,"Items":["GET","HEAD"]}},
  "CachePolicyId":"4135ea2d-6df8-44a3-9df3-4b5a84be39ad","OriginRequestPolicyId":"b689b0a8-53d0-40ab-baf2-68738e2966ac"},
 "CacheBehaviors":{"Quantity":1,"Items":[{"PathPattern":"/images/*","TargetOriginId":"s3","ViewerProtocolPolicy":"redirect-to-https","Compress":true,
  "AllowedMethods":{"Quantity":2,"Items":["GET","HEAD"],"CachedMethods":{"Quantity":2,"Items":["GET","HEAD"]}},
  "CachePolicyId":"658327ea-f89d-4fab-a63d-7e88639e58f6"}]}}
JSON
read CF_ID CF_DOMAIN CF_ARN < <(aws cloudfront create-distribution --distribution-config file:///tmp/cf.json --query 'Distribution.[Id,DomainName,ARN]' --output text)
S CF_ID $CF_ID; S CF_DOMAIN $CF_DOMAIN
aws s3api put-bucket-policy --bucket $BUCKET --policy "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",
 \"Principal\":{\"Service\":\"cloudfront.amazonaws.com\"},\"Action\":\"s3:GetObject\",\"Resource\":\"arn:aws:s3:::$BUCKET/*\",
 \"Condition\":{\"StringEquals\":{\"AWS:SourceArn\":\"$CF_ARN\"}}}]}"

# Scaling: one server per 60 requests, plus "Ramadan & seasons" (3 servers from Maghrib to Suhoor)
LB_SUF=${ALB_ARN#*loadbalancer/}; TG_SUF=${TG_ARN##*:}
aws autoscaling put-scaling-policy --auto-scaling-group-name fawh-asg --policy-name fawh-requests \
  --policy-type TargetTrackingScaling --estimated-instance-warmup 120 \
  --target-tracking-configuration "{\"PredefinedMetricSpecification\":{\"PredefinedMetricType\":\"ALBRequestCountPerTarget\",\"ResourceLabel\":\"$LB_SUF/$TG_SUF\"},\"TargetValue\":60}"
aws autoscaling put-scheduled-update-group-action --auto-scaling-group-name fawh-asg --scheduled-action-name ramadan-evening-peak \
  --recurrence "0 18 * * *" --time-zone Asia/Riyadh --start-time 2027-02-07T00:00:00Z --end-time 2027-03-10T00:00:00Z --min-size 3 --desired-capacity 3
aws autoscaling put-scheduled-update-group-action --auto-scaling-group-name fawh-asg --scheduled-action-name ramadan-after-suhoor \
  --recurrence "0 4 * * *" --time-zone Asia/Riyadh --start-time 2027-02-07T00:01:00Z --end-time 2027-03-10T00:00:00Z --min-size 2 --desired-capacity 2

# Alerts to the team by email
S SNS_ARN $(aws sns create-topic --name fawh-alerts --query TopicArn --output text)
aws sns subscribe --topic-arn $SNS_ARN --protocol email --notification-endpoint $TEAM_EMAIL
A() { aws cloudwatch put-metric-alarm --alarm-name "$1" --namespace "$2" --metric-name "$3" --statistic "$4" \
  --period 60 --evaluation-periods "$5" --threshold "$6" --comparison-operator GreaterThanThreshold \
  --treat-missing-data notBreaching --dimensions $7 --alarm-actions $SNS_ARN --ok-actions $SNS_ARN; }
A fawh-unhealthy-server AWS/ApplicationELB UnHealthyHostCount Maximum 1 0 "Name=LoadBalancer,Value=$LB_SUF Name=TargetGroup,Value=$TG_SUF"
A fawh-5xx-errors AWS/ApplicationELB HTTPCode_Target_5XX_Count Sum 3 10 "Name=LoadBalancer,Value=$LB_SUF"
A fawh-slow-response AWS/ApplicationELB TargetResponseTime Average 3 1 "Name=LoadBalancer,Value=$LB_SUF"
A fawh-db-cpu AWS/RDS CPUUtilization Average 5 80 "Name=DBInstanceIdentifier,Value=fawh-db"
echo "Store: https://$CF_DOMAIN"
