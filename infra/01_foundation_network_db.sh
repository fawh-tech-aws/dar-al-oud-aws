#!/usr/bin/env bash
# =====================================================================
#  فوح تقني — أوامر الليلة (7 ديسمبر): الأساس والبيانات
#  تُشغَّل من AWS CloudShell في المنطقة us-east-1، قسماً قسماً.
#  انسخ كل قسم والصقه وحده، وتأكد من نجاحه قبل الذي بعده.
#  كل المعرّفات تُحفظ في ~/fawh.env، فلو انقطعت الجلسة اكتب:  source ~/fawh.env
#  (لا نستخدم set -e: الأوامر تُلصق في جلسة تفاعلية، وأي خطأ كان سيغلق CloudShell)
# =====================================================================
export AWS_REGION=us-east-1 AWS_DEFAULT_REGION=us-east-1
ENVF=~/fawh.env; touch "$ENVF"; source "$ENVF"
save() { echo "export $1=\"$2\"" >> "$ENVF"; export "$1"="$2"; echo "  $1=$2"; }

# ---------------------------------------------------------------------
# 0) القيم الأساسية (مأخوذة من README حزمة البداية)
# ---------------------------------------------------------------------
save PROJECT    fawh
save TEAM_EMAIL "alshehri.abdalah@gmail.com"
save REPO_URL   "https://github.com/AymanMahmoud33/dar-al-oud-store.git"
save APP_PORT   8000          # المتجر يعمل بـ gunicorn على 8000
save DB_NAME    store
save DB_ADMIN   fawhadmin     # للتحميل وإنشاء المستخدمين فقط، لا يستخدمه المتجر
save ACCOUNT_ID "$(aws sts get-caller-identity --query Account --output text)"
read -r AZ1 AZ2 < <(aws ec2 describe-availability-zones --query 'AvailabilityZones[0:2].ZoneName' --output text)
save AZ1 "$AZ1"; save AZ2 "$AZ2"

# ---------------------------------------------------------------------
# 1) تنبيه الميزانية عند 15 و25 دولاراً (الحساب يُجمَّد عند 40)
# ---------------------------------------------------------------------
cat > /tmp/budget.json <<EOF
{"BudgetName":"${PROJECT}-budget","BudgetLimit":{"Amount":"40","Unit":"USD"},"TimeUnit":"MONTHLY","BudgetType":"COST"}
EOF
cat > /tmp/notif.json <<EOF
[{"Notification":{"NotificationType":"ACTUAL","ComparisonOperator":"GREATER_THAN","Threshold":15,"ThresholdType":"ABSOLUTE_VALUE"},
  "Subscribers":[{"SubscriptionType":"EMAIL","Address":"${TEAM_EMAIL}"}]},
 {"Notification":{"NotificationType":"ACTUAL","ComparisonOperator":"GREATER_THAN","Threshold":25,"ThresholdType":"ABSOLUTE_VALUE"},
  "Subscribers":[{"SubscriptionType":"EMAIL","Address":"${TEAM_EMAIL}"}]}]
EOF
aws budgets create-budget --account-id "$ACCOUNT_ID" --budget file:///tmp/budget.json \
  --notifications-with-subscribers file:///tmp/notif.json

# ---------------------------------------------------------------------
# 2) فحص الصلاحيات (أهم 10 دقائق). أي AccessDenied: صوّره وأرسله للمنظمين ولـ Claude فوراً
# ---------------------------------------------------------------------
cat > /tmp/ec2-trust.json <<'EOF'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}
EOF
aws iam create-role --role-name ${PROJECT}-ec2-role --assume-role-policy-document file:///tmp/ec2-trust.json
aws iam attach-role-policy --role-name ${PROJECT}-ec2-role --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore
# قراءة أسرار المتجر فقط (/fawh/*) — أقل صلاحية
cat > /tmp/ssm-read.json <<EOF
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["ssm:GetParameter","ssm:GetParameters","ssm:GetParametersByPath"],
 "Resource":"arn:aws:ssm:us-east-1:${ACCOUNT_ID}:parameter/${PROJECT}/*"}]}
EOF
aws iam put-role-policy --role-name ${PROJECT}-ec2-role --policy-name read-${PROJECT}-params --policy-document file:///tmp/ssm-read.json
aws iam create-instance-profile --instance-profile-name ${PROJECT}-ec2-profile
aws iam add-role-to-instance-profile --instance-profile-name ${PROJECT}-ec2-profile --role-name ${PROJECT}-ec2-role
# Bedrock: هل نماذج Claude ظاهرة؟ (فارغ = مشكلة صلاحية)
aws bedrock list-foundation-models --by-provider anthropic --query 'modelSummaries[].modelId' --output text

# ---------------------------------------------------------------------
# 3) الشبكة: VPC بمنطقتي توافر، شبكتان عامتان وخاصتان، بلا NAT
# ---------------------------------------------------------------------
save VPC_ID "$(aws ec2 create-vpc --cidr-block 10.20.0.0/16 \
  --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=${PROJECT}-vpc}]" --query Vpc.VpcId --output text)"
aws ec2 modify-vpc-attribute --vpc-id $VPC_ID --enable-dns-hostnames
mk_subnet() { aws ec2 create-subnet --vpc-id $VPC_ID --cidr-block $1 --availability-zone $2 \
  --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=${PROJECT}-$3}]" --query Subnet.SubnetId --output text; }
save PUB_A  "$(mk_subnet 10.20.1.0/24  $AZ1 public-a)"
save PUB_B  "$(mk_subnet 10.20.2.0/24  $AZ2 public-b)"
save PRIV_A "$(mk_subnet 10.20.11.0/24 $AZ1 private-a)"
save PRIV_B "$(mk_subnet 10.20.12.0/24 $AZ2 private-b)"
for s in $PUB_A $PUB_B; do aws ec2 modify-subnet-attribute --subnet-id $s --map-public-ip-on-launch; done
save IGW_ID "$(aws ec2 create-internet-gateway --query InternetGateway.InternetGatewayId --output text)"
aws ec2 attach-internet-gateway --internet-gateway-id $IGW_ID --vpc-id $VPC_ID
save PUB_RT "$(aws ec2 create-route-table --vpc-id $VPC_ID --query RouteTable.RouteTableId --output text)"
aws ec2 create-route --route-table-id $PUB_RT --destination-cidr-block 0.0.0.0/0 --gateway-id $IGW_ID
for s in $PUB_A $PUB_B; do aws ec2 associate-route-table --route-table-id $PUB_RT --subnet-id $s; done
# الشبكتان الخاصتان بلا طريق للإنترنت: للقاعدة فقط.

# ---------------------------------------------------------------------
# 4) مجموعات الأمان: CloudFront ← ALB ← الخوادم ← القاعدة (لا SSH)
# ---------------------------------------------------------------------
mk_sg() { aws ec2 create-security-group --vpc-id $VPC_ID --group-name ${PROJECT}-$1 --description "$2" --query GroupId --output text; }
save SG_ALB "$(mk_sg alb 'ALB: CloudFront only')"
save SG_APP "$(mk_sg app 'App servers: from ALB only, no SSH')"
save SG_DB  "$(mk_sg db  'RDS: MySQL from app only')"
save CF_PL "$(aws ec2 describe-managed-prefix-lists \
  --filters Name=prefix-list-name,Values=com.amazonaws.global.cloudfront.origin-facing \
  --query 'PrefixLists[0].PrefixListId' --output text)"
aws ec2 authorize-security-group-ingress --group-id $SG_ALB \
  --ip-permissions "IpProtocol=tcp,FromPort=80,ToPort=80,PrefixListIds=[{PrefixListId=$CF_PL}]"
aws ec2 authorize-security-group-ingress --group-id $SG_APP --protocol tcp --port $APP_PORT --source-group $SG_ALB
aws ec2 authorize-security-group-ingress --group-id $SG_DB  --protocol tcp --port 3306      --source-group $SG_APP

# ---------------------------------------------------------------------
# 5) الأسرار في Parameter Store (لا كلمة مرور في الكود ولا في GitHub)
# ---------------------------------------------------------------------
rnd() { openssl rand -base64 30 | tr -d '/+=' | cut -c1-24; }
put() { aws ssm put-parameter --name "/${PROJECT}/$1" --type "$2" --value "$3" --overwrite >/dev/null && echo "  /${PROJECT}/$1"; }
ADMIN_PASS="$(rnd)"
put db/admin_password   SecureString "$ADMIN_PASS"
put db/app_password     SecureString "$(rnd)"     # المتجر: SELECT/INSERT/UPDATE/DELETE فقط
put db/report_password  SecureString "$(rnd)"     # تقرير الذكاء الاصطناعي: قراءة view بلا بيانات شخصية
put db/writer_password  SecureString "$(rnd)"     # أوصاف المنتجات: كتابة جدول الأوصاف فقط
put app/secret_key      SecureString "$(openssl rand -hex 32)"   # واحد لكل الخوادم = السلة لا تضيع
put app/admin_password  SecureString "$(rnd)"     # يفتح /admin/orders لعرض الطلبات أثناء التحكيم
put db/name             String "$DB_NAME"

# ---------------------------------------------------------------------
# 6) RDS MySQL Multi-AZ على db.t3.micro (نحو 20 دقيقة) — نفّذ الخطوة 7 أثناء الانتظار
#    إن رُفض --multi-az: أرسل الخطأ لـ Claude قبل أي شيء.
# ---------------------------------------------------------------------
aws rds create-db-subnet-group --db-subnet-group-name ${PROJECT}-db-subnets \
  --db-subnet-group-description "private subnets" --subnet-ids $PRIV_A $PRIV_B
aws rds create-db-instance --db-instance-identifier ${PROJECT}-db \
  --engine mysql --db-instance-class db.t3.micro --multi-az \
  --allocated-storage 20 --storage-type gp3 --no-publicly-accessible \
  --db-subnet-group-name ${PROJECT}-db-subnets --vpc-security-group-ids $SG_DB \
  --master-username "$DB_ADMIN" --master-user-password "$ADMIN_PASS" --db-name "$DB_NAME" \
  --backup-retention-period 7 --copy-tags-to-snapshot --deletion-protection
unset ADMIN_PASS

# ---------------------------------------------------------------------
# 7) سطل الصور في S3 (خاص؛ CloudFront سيقرأ منه غداً)
# ---------------------------------------------------------------------
save BUCKET "${PROJECT}-images-${ACCOUNT_ID}"
aws s3 mb s3://$BUCKET
git clone "$REPO_URL" ~/starter
aws s3 sync ~/starter/images s3://$BUCKET/images/
aws s3 ls s3://$BUCKET/images/ | wc -l          # يجب أن يكون 30

# ---------------------------------------------------------------------
# 8) خادم مؤقت لتحميل البيانات (يُحذف بعد الانتهاء)
# ---------------------------------------------------------------------
aws rds wait db-instance-available --db-instance-identifier ${PROJECT}-db
save DB_HOST "$(aws rds describe-db-instances --db-instance-identifier ${PROJECT}-db \
  --query 'DBInstances[0].Endpoint.Address' --output text)"
put db/host String "$DB_HOST"
aws rds describe-db-instances --db-instance-identifier ${PROJECT}-db \
  --query 'DBInstances[0].[MultiAZ,AvailabilityZone,SecondaryAvailabilityZone,EngineVersion]' --output text
save AMI "$(aws ssm get-parameter --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 --query Parameter.Value --output text)"
save LOADER_ID "$(aws ec2 run-instances --image-id $AMI --instance-type t3.micro \
  --subnet-id $PUB_A --security-group-ids $SG_APP --iam-instance-profile Name=${PROJECT}-ec2-profile \
  --metadata-options HttpTokens=required \
  --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=${PROJECT}-loader}]" \
  --query 'Instances[0].InstanceId' --output text)"
aws ec2 wait instance-status-ok --instance-ids $LOADER_ID
echo "ادخل للخادم: الكونسول > EC2 > ${PROJECT}-loader > Connect > Session Manager"

# =====================================================================
#  داخل الخادم المؤقت — انسخ ما بين السطرين والصقه هناك
#  (Amazon Linux 2023 يأتي بـ Python 3.9، والمتجر يحتاج 3.10 أو أحدث، لذلك نثبّت 3.11)
# =====================================================================
: <<'ON_LOADER'
sudo dnf install -y git python3.11 python3.11-pip
export AWS_DEFAULT_REGION=us-east-1
P() { aws ssm get-parameter --name "/fawh/$1" --with-decryption --query Parameter.Value --output text; }
git clone https://github.com/AymanMahmoud33/dar-al-oud-store.git ~/store && cd ~/store
python3.11 -m venv .venv && source .venv/bin/activate && pip install -q -r requirements.txt
curl -s -o rds-ca.pem https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem
export DB_HOST=$(P db/host) DB_NAME=store DB_USER=fawhadmin DB_PASSWORD=$(P db/admin_password) DB_SSL_CA=$PWD/rds-ca.pem

# (أ) تحميل البيانات: يجب أن يطبع  Loaded 30 products and 60 orders
python load_data.py --yes

# (ب) مستخدمو القاعدة بأقل صلاحية + view بلا بيانات شخصية لتقرير الذكاء الاصطناعي
export APP_PW=$(P db/app_password) REPORT_PW=$(P db/report_password) WRITER_PW=$(P db/writer_password)
python - <<'PY'
import os, pymysql
c = pymysql.connect(host=os.environ["DB_HOST"], user=os.environ["DB_USER"], password=os.environ["DB_PASSWORD"],
                    database="store", ssl_ca=os.environ["DB_SSL_CA"], autocommit=True)
stmts = [
 f"CREATE USER IF NOT EXISTS 'store_app'@'%' IDENTIFIED BY '{os.environ['APP_PW']}'",
 "GRANT SELECT, INSERT, UPDATE, DELETE ON store.* TO 'store_app'@'%'",
 """CREATE OR REPLACE VIEW v_sales AS
    SELECT o.id AS order_id, DATE(o.created_at) AS order_date, o.country, o.status,
           p.id AS product_id, p.name AS product, p.category, oi.quantity, oi.unit_price_sar,
           oi.quantity * oi.unit_price_sar AS line_total_sar
    FROM orders o JOIN order_items oi ON oi.order_id = o.id JOIN products p ON p.id = oi.product_id""",
 f"CREATE USER IF NOT EXISTS 'ai_report'@'%' IDENTIFIED BY '{os.environ['REPORT_PW']}'",
 "GRANT SELECT ON store.v_sales TO 'ai_report'@'%'",
 f"CREATE USER IF NOT EXISTS 'ai_writer'@'%' IDENTIFIED BY '{os.environ['WRITER_PW']}'",
 "GRANT SELECT ON store.products TO 'ai_writer'@'%'",
 "GRANT SELECT, INSERT, UPDATE ON store.product_descriptions TO 'ai_writer'@'%'",
]
with c.cursor() as cur:
    for s in stmts: cur.execute(s)
    cur.execute("SELECT (SELECT COUNT(*) FROM products),(SELECT COUNT(*) FROM orders),(SELECT COUNT(*) FROM v_sales)")
    print("products, orders, sales lines:", cur.fetchone())
PY

# (ج) تجربة سريعة: المتجر يعمل من هذا الخادم بمستخدم المتجر المحدود
export DB_USER=store_app DB_PASSWORD=$APP_PW SECRET_KEY=$(P app/secret_key)
timeout 15 gunicorn -w 1 -b 127.0.0.1:8000 app:app & sleep 5; curl -s localhost:8000/ | grep -c 'product' ; wait
ON_LOADER

# ---------------------------------------------------------------------
# 9) بعد ظهور 30 منتجاً و60 طلباً: احذف الخادم المؤقت، وارفع هذا الملف إلى GitHub
# ---------------------------------------------------------------------
aws ec2 terminate-instances --instance-ids $LOADER_ID
echo "نقطة تفتيش الليلة: البيانات في RDS، والمستخدمون جاهزون، والخادم المؤقت محذوف."
