#!/usr/bin/env python3
"""SigV4 参考实现（Python hashlib/hmac，可信参照）。与 poc/sigv4-test.lume 对拍。
输出 canonical request / string-to-sign / signature，供 diff。"""
import hashlib
import hmac


def sign(key, msg):
    return hmac.new(key, msg.encode(), hashlib.sha256).digest()


def hexh(b):
    return b.hex()


def sha256hex(s):
    return hashlib.sha256(s.encode()).hexdigest()


SECRET = "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
ACCESS = "AKIDEXAMPLE"
REGION, SERVICE = "us-east-1", "bedrock"
METHOD, URI, QUERY = "POST", "/model/ai21.jamba-instruct-v1/invoke", ""
AMZ, DATE = "20261128T120000Z", "20261128"
PAYLOAD = '{"model":"claude-3-5-haiku","messages":[{"role":"user","content":"hi"}]}'

payload_hash = sha256hex(PAYLOAD)
H = {
    "content-type": "application/json",
    "host": "bedrock.us-east-1.amazonaws.com",
    "x-amz-content-sha256": payload_hash,
    "x-amz-date": AMZ,
}
ckeys = sorted(H.keys())
canon_headers = "".join(k + ":" + H[k].strip() + "\n" for k in ckeys)
signed = ";".join(ckeys)
canon_req = "\n".join([METHOD, URI, QUERY, canon_headers, signed, payload_hash])
scope = f"{DATE}/{REGION}/{SERVICE}/aws4_request"
sts = "\n".join(["AWS4-HMAC-SHA256", AMZ, scope, sha256hex(canon_req)])
kDate = sign(("AWS4" + SECRET).encode(), DATE)
kRegion = sign(kDate, REGION)
kService = sign(kRegion, SERVICE)
kSigning = sign(kService, "aws4_request")
signature = hexh(sign(kSigning, sts))
print("canon_req=" + canon_req)
print("sts=" + sts)
print("signature=" + signature)
print("authorization=AWS4-HMAC-SHA256 Credential=" + ACCESS + "/" + scope +
      ", SignedHeaders=" + signed + ", Signature=" + signature)
