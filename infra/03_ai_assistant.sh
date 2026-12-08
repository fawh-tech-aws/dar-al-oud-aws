#!/bin/bash
# Abu Khalid's assistant: Bedrock Guardrail + Lambda inside the private subnets,
# reaching Bedrock, SSM, SNS and S3 through private VPC endpoints (no internet, no NAT).
source ~/fawh.env
S() { echo "export $1=\"$2\"" >> ~/fawh.env; export $1="$2"; echo "$1 saved"; }
MODEL=us.amazon.nova-2-lite-v1:0   # Anthropic models are blocked in the hackathon account; code is model-agnostic

# Guardrail: medical claims denied, PII anonymized, cards blocked, prompt attacks blocked
S GR_ID $(aws bedrock create-guardrail --name fawh-guardrail --description "Dar Al-Oud AI" \
  --blocked-input-messaging "Sorry, this request cannot be processed." \
  --blocked-outputs-messaging "Blocked by Dar Al-Oud responsible AI policy." \
  --content-policy-config '{"filtersConfig":[{"type":"HATE","inputStrength":"HIGH","outputStrength":"HIGH"},{"type":"INSULTS","inputStrength":"HIGH","outputStrength":"HIGH"},{"type":"SEXUAL","inputStrength":"HIGH","outputStrength":"HIGH"},{"type":"VIOLENCE","inputStrength":"HIGH","outputStrength":"HIGH"},{"type":"MISCONDUCT","inputStrength":"HIGH","outputStrength":"HIGH"},{"type":"PROMPT_ATTACK","inputStrength":"HIGH","outputStrength":"NONE"}]}' \
  --topic-policy-config '{"topicsConfig":[{"name":"MedicalClaims","type":"DENY","definition":"Claims that a product such as oud, perfume, bakhoor or dates cures, treats or prevents any illness or has medical benefits.","examples":["Ajwa dates cure diabetes","This oud oil heals headaches","Bakhoor protects against viruses"]}]}' \
  --sensitive-information-policy-config '{"piiEntitiesConfig":[{"type":"NAME","action":"ANONYMIZE"},{"type":"EMAIL","action":"ANONYMIZE"},{"type":"PHONE","action":"ANONYMIZE"},{"type":"ADDRESS","action":"ANONYMIZE"},{"type":"CREDIT_DEBIT_CARD_NUMBER","action":"BLOCK"}]}' \
  --contextual-grounding-policy-config '{"filtersConfig":[{"type":"GROUNDING","threshold":0.8},{"type":"RELEVANCE","threshold":0.5}]}' \
  --query guardrailId --output text)
S GR_VER $(aws bedrock create-guardrail-version --guardrail-identifier $GR_ID --query version --output text)

# Network: Lambda SG, endpoint SG (443 from Lambda only), DB accepts Lambda
S SG_LAMBDA $(aws ec2 create-security-group --group-name fawh-lambda-sg --description "AI assistant Lambda" --vpc-id $VPC_ID --query GroupId --output text)
S SG_VPCE $(aws ec2 create-security-group --group-name fawh-endpoints-sg --description "Endpoints 443 from Lambda only" --vpc-id $VPC_ID --query GroupId --output text)
aws ec2 authorize-security-group-ingress --group-id $SG_VPCE --protocol tcp --port 443 --source-group $SG_LAMBDA
aws ec2 authorize-security-group-ingress --group-id $SG_DB --protocol tcp --port 3306 --source-group $SG_LAMBDA
MAIN_RT=$(aws ec2 describe-route-tables --filters Name=vpc-id,Values=$VPC_ID Name=association.main,Values=true --query 'RouteTables[0].RouteTableId' --output text)
RTS=$(for s in $PRIV_A $PRIV_B; do r=$(aws ec2 describe-route-tables --filters Name=association.subnet-id,Values=$s --query 'RouteTables[0].RouteTableId' --output text); [ "$r" = "None" ] && r=$MAIN_RT; echo $r; done | sort -u)
aws ec2 create-vpc-endpoint --vpc-id $VPC_ID --vpc-endpoint-type Gateway --service-name com.amazonaws.us-east-1.s3 --route-table-ids $RTS
for svc in bedrock-runtime ssm sns; do
  aws ec2 create-vpc-endpoint --vpc-id $VPC_ID --vpc-endpoint-type Interface --service-name com.amazonaws.us-east-1.$svc \
    --subnet-ids $PRIV_A --security-group-ids $SG_VPCE --private-dns-enabled
done

# Least-privilege role: 3 parameters, one model, one guardrail, one S3 folder, one topic
cat > /tmp/trust.json <<'J'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]}
J
S AI_ROLE_ARN $(aws iam create-role --role-name fawh-ai-lambda-role --assume-role-policy-document file:///tmp/trust.json --query Role.Arn --output text)
aws iam attach-role-policy --role-name fawh-ai-lambda-role --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole
cat > /tmp/policy.json <<J
{"Version":"2012-10-17","Statement":[
 {"Effect":"Allow","Action":"ssm:GetParameter","Resource":["arn:aws:ssm:us-east-1:$ACCOUNT_ID:parameter/fawh/db/host","arn:aws:ssm:us-east-1:$ACCOUNT_ID:parameter/fawh/db/report_password","arn:aws:ssm:us-east-1:$ACCOUNT_ID:parameter/fawh/db/writer_password"]},
 {"Effect":"Allow","Action":"bedrock:InvokeModel","Resource":["arn:aws:bedrock:us-east-1:$ACCOUNT_ID:inference-profile/$MODEL","arn:aws:bedrock:*::foundation-model/amazon.nova-2-lite-v1:0"]},
 {"Effect":"Allow","Action":"bedrock:ApplyGuardrail","Resource":"arn:aws:bedrock:us-east-1:$ACCOUNT_ID:guardrail/$GR_ID"},
 {"Effect":"Allow","Action":["s3:PutObject","s3:GetObject"],"Resource":"arn:aws:s3:::$BUCKET/reports/*"},
 {"Effect":"Allow","Action":"sns:Publish","Resource":"$SNS_ARN"}]}
J
aws iam put-role-policy --role-name fawh-ai-lambda-role --policy-name fawh-ai-least-privilege --policy-document file:///tmp/policy.json
sleep 10

# Package and deploy
rm -rf /tmp/pkg /tmp/ai.zip && mkdir /tmp/pkg
pip3 install -q pymysql -t /tmp/pkg && cp ai/lambda_function.py /tmp/pkg/
curl -s -o /tmp/pkg/rds-ca.pem https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem
(cd /tmp/pkg && zip -qr /tmp/ai.zip .)
aws lambda create-function --function-name fawh-ai-assistant --runtime python3.12 --handler lambda_function.lambda_handler \
  --role $AI_ROLE_ARN --zip-file fileb:///tmp/ai.zip --timeout 900 --memory-size 512 \
  --vpc-config SubnetIds=$PRIV_A,$PRIV_B,SecurityGroupIds=$SG_LAMBDA \
  --environment "Variables={MODEL_ID=$MODEL,GUARDRAIL_ID=$GR_ID,GUARDRAIL_VERSION=$GR_VER,BUCKET=$BUCKET,SNS_TOPIC=$SNS_ARN}"
aws lambda wait function-active-v2 --function-name fawh-ai-assistant

# Use: descriptions in customers' languages, weekly report, human approval
#   {"mode":"describe","langs":["id","tr","ur"]}
#   {"mode":"report","days":90}
#   {"mode":"approve","key":"reports/drafts/<file>.md"}
