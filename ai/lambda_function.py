"""Dar Al-Oud AI assistant (one Lambda, three modes).

mode=report   weekly sales report for Abu Khalid: SQL aggregates -> Claude -> Guardrail
              -> number check -> draft in S3 -> SNS asks a human to review. Nothing is sent
              to anyone before approval.
mode=approve  a human approves a draft (key) -> copied to reports/approved/ -> SNS final.
mode=describe product descriptions in customers' languages (id, tr, ur) -> Guardrail
              (blocks medical claims) -> product_descriptions table -> shown in the store.
"""
import datetime as dt
import json
import os
import re

import boto3
import pymysql

REGION = os.environ.get("AWS_REGION", "us-east-1")
MODEL_ID = os.environ["MODEL_ID"]
GR_ID = os.environ["GUARDRAIL_ID"]
GR_VER = os.environ["GUARDRAIL_VERSION"]
BUCKET = os.environ["BUCKET"]
TOPIC = os.environ["SNS_TOPIC"]
CA = os.path.join(os.path.dirname(__file__), "rds-ca.pem")

ssm = boto3.client("ssm", region_name=REGION)
brt = boto3.client("bedrock-runtime", region_name=REGION)
s3 = boto3.client("s3", region_name=REGION)
sns = boto3.client("sns", region_name=REGION)

LANGS = {"id": "Bahasa Indonesia", "tr": "Turkish", "ur": "Urdu"}


def param(name):
    return ssm.get_parameter(Name=f"/fawh/{name}", WithDecryption=True)["Parameter"]["Value"]


def db(user, pw_param):
    return pymysql.connect(host=param("db/host"), user=user, password=param(pw_param),
                           database="store", ssl_ca=CA, autocommit=True,
                           cursorclass=pymysql.cursors.DictCursor, connect_timeout=8)


def ask_claude(system, prompt, max_tokens=1200):
    r = brt.converse(modelId=MODEL_ID, system=[{"text": system}],
                     messages=[{"role": "user", "content": [{"text": prompt}]}],
                     inferenceConfig={"maxTokens": max_tokens, "temperature": 0.2})
    return r["output"]["message"]["content"][0]["text"].strip()


def guard(text):
    """Returns (allowed, text_after_guardrail, reasons)."""
    r = brt.apply_guardrail(guardrailIdentifier=GR_ID, guardrailVersion=GR_VER, source="OUTPUT",
                            content=[{"text": {"text": text}}])
    reasons = []
    for a in r.get("assessments", []):
        for t in a.get("topicPolicy", {}).get("topics", []):
            reasons.append(f"topic:{t['name']}")
        for f in a.get("contentPolicy", {}).get("filters", []):
            reasons.append(f"content:{f['type']}")
        for p in a.get("sensitiveInformationPolicy", {}).get("piiEntities", []):
            reasons.append(f"pii:{p['type']}:{p['action']}")
    out = r["outputs"][0]["text"] if r.get("outputs") else text
    blocked = r["action"] == "GUARDRAIL_INTERVENED" and any(x.startswith(("topic", "content")) for x in reasons)
    return (not blocked), out, reasons


# ---------------------------------------------------------------- weekly report
def sales_facts(days):
    with db("ai_report", "db/report_password") as c, c.cursor() as cur:
        cur.execute("SELECT MAX(order_date) d FROM v_sales")
        end = cur.fetchone()["d"]
        start = end - dt.timedelta(days=days - 1)
        w = "WHERE order_date BETWEEN %s AND %s AND status <> 'cancelled'"
        cur.execute(f"SELECT COUNT(DISTINCT order_id) orders, ROUND(SUM(line_total_sar),2) revenue, "
                    f"SUM(quantity) units FROM v_sales {w}", (start, end))
        totals = cur.fetchone()
        cur.execute(f"SELECT product, ROUND(SUM(line_total_sar),2) revenue, SUM(quantity) units "
                    f"FROM v_sales {w} GROUP BY product ORDER BY revenue DESC LIMIT 5", (start, end))
        top = cur.fetchall()
        cur.execute(f"SELECT country, COUNT(DISTINCT order_id) orders, ROUND(SUM(line_total_sar),2) revenue "
                    f"FROM v_sales {w} GROUP BY country ORDER BY revenue DESC LIMIT 5", (start, end))
        countries = cur.fetchall()
        cur.execute(f"SELECT category, ROUND(SUM(line_total_sar),2) revenue FROM v_sales {w} "
                    f"GROUP BY category ORDER BY revenue DESC", (start, end))
        cats = cur.fetchall()
    rev = float(totals["revenue"] or 0)
    for row in cats:
        row["share_pct"] = round(100 * float(row["revenue"]) / rev) if rev else 0
    facts = {"period_start": str(start), "period_end": str(end), "days": days,
             "orders": totals["orders"], "revenue_sar": rev, "units": int(totals["units"] or 0),
             "avg_order_sar": round(rev / totals["orders"], 2) if totals["orders"] else 0,
             "top_products": top, "top_countries": countries, "categories": cats}
    return json.loads(json.dumps(facts, default=str))


def numbers_in(text):
    text = text.translate(str.maketrans("٠١٢٣٤٥٦٧٨٩٫٬", "0123456789.,"))
    return {float(n.replace(",", "")) for n in re.findall(r"\d[\d,]*(?:\.\d+)?", text)}


def check_numbers(report, facts):
    allowed = numbers_in(json.dumps(facts, ensure_ascii=False)) | set(range(0, 11))
    unknown = sorted(n for n in numbers_in(report) if n not in allowed and round(n) not in allowed)
    return unknown


def report(event):
    days = int(event.get("days", 90))
    facts = sales_facts(days)
    system = ("You write a short weekly sales report in Arabic for Abu Khalid, owner of Dar Al-Oud, "
              "a Madinah shop selling oud, bakhoor, perfumes and dates. Use ONLY the numbers in the "
              "JSON facts. Never calculate or invent a number. Never mention customer names or emails. "
              "Never make health or medical claims. Do not write any person's name. Structure: 1) summary in 3 lines, 2) top products, "
              "3) top countries, 4) three practical recommendations. Plain markdown, under 250 words.")
    draft = ask_claude(system, "Facts:\n" + json.dumps(facts, ensure_ascii=False))
    ok, guarded, reasons = guard(draft)
    unknown = check_numbers(guarded, facts)
    status = "READY_FOR_REVIEW" if ok and not unknown else "NEEDS_ATTENTION"
    key = f"reports/drafts/report-{dt.date.today()}-{dt.datetime.utcnow():%H%M%S}.md"
    body = (f"<!-- status: {status} | guardrail: {reasons or 'clean'} | unverified numbers: {unknown or 'none'} -->\n"
            f"# تقرير مبيعات دار العود ({facts['period_start']} → {facts['period_end']})\n\n"
            f"{guarded if ok else '(blocked by guardrail)'}\n")
    s3.put_object(Bucket=BUCKET, Key=key, Body=body.encode(), ContentType="text/markdown; charset=utf-8")
    s3.put_object(Bucket=BUCKET, Key=key.replace(".md", ".facts.json"),
                  Body=json.dumps(facts, ensure_ascii=False, indent=1).encode(), ContentType="application/json")
    sns.publish(TopicArn=TOPIC, Subject=f"Dar Al-Oud report draft: {status}",
                Message=(f"A new AI sales report draft needs human review before it is sent to Abu Khalid.\n\n"
                         f"Status: {status}\nGuardrail: {reasons or 'clean'}\n"
                         f"Numbers not found in the data: {unknown or 'none'}\n"
                         f"Draft: s3://{BUCKET}/{key}\n\n"
                         f"To approve, run the Lambda with {{\"mode\":\"approve\",\"key\":\"{key}\"}}"))
    return {"status": status, "draft": key, "guardrail": reasons, "unverified_numbers": unknown}


def approve(event):
    key = event["key"]
    if not key.startswith("reports/drafts/"):
        raise ValueError("only drafts can be approved")
    text = s3.get_object(Bucket=BUCKET, Key=key)["Body"].read().decode()
    if "status: READY_FOR_REVIEW" not in text:
        raise ValueError("draft is not READY_FOR_REVIEW; fix it first")
    final = key.replace("reports/drafts/", "reports/approved/")
    s3.copy_object(Bucket=BUCKET, CopySource={"Bucket": BUCKET, "Key": key}, Key=final)
    report_text = text.split("-->", 1)[1].strip()
    sns.publish(TopicArn=TOPIC, Subject="Dar Al-Oud weekly report (approved)", Message=report_text[:200000])
    return {"approved": final}


# ---------------------------------------------------------- product descriptions
def describe(event):
    langs = [l for l in event.get("langs", list(LANGS)) if l in LANGS]
    limit = int(event.get("limit", 30))
    done, blocked = 0, []
    with db("ai_writer", "db/writer_password") as c, c.cursor() as cur:
        cur.execute("SELECT id, name, name_ar, category, description FROM products ORDER BY id LIMIT %s", (limit,))
        products = cur.fetchall()
        for lang in langs:
            cur.execute("SELECT product_id FROM product_descriptions WHERE lang=%s", (lang,))
            have = {r["product_id"] for r in cur.fetchall()}
            for p in products:
                if p["id"] in have:
                    continue
                system = (f"You write product descriptions for an online shop in Madinah. Write in {LANGS[lang]} only. "
                          "2 sentences, warm and accurate, based ONLY on the given product facts. "
                          "No health or medical claims. No prices. No made-up facts. Output the description only.")
                text = ask_claude(system, json.dumps(p, ensure_ascii=False), max_tokens=300)
                ok, guarded, reasons = guard(text)
                if not ok:
                    blocked.append({"product": p["id"], "lang": lang, "reasons": reasons})
                    continue
                cur.execute("INSERT INTO product_descriptions (product_id, lang, description) VALUES (%s,%s,%s) "
                            "ON DUPLICATE KEY UPDATE description=VALUES(description)", (p["id"], lang, guarded))
                done += 1
    return {"written": done, "blocked": blocked, "langs": langs}


def lambda_handler(event, context):
    mode = (event or {}).get("mode", "report")
    result = {"report": report, "approve": approve, "describe": describe}[mode](event or {})
    print(json.dumps(result, ensure_ascii=False, default=str))
    return result
