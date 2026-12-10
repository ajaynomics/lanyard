# DKIM test fixture. Test-only key, made here and discarded with the container.
import base64, dkim, sys, importlib.metadata as md
from cryptography.hazmat.primitives.asymmetric import rsa
from cryptography.hazmat.primitives import serialization
k = rsa.generate_private_key(public_exponent=65537, key_size=2048)
priv = k.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.TraditionalOpenSSL, serialization.NoEncryption())
pub = k.public_key().public_bytes(serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)
txt = "v=DKIM1; k=rsa; p=" + base64.b64encode(pub).decode()
open("/out/fixture._domainkey.agents.example.txt", "w").write(txt + "\n")
msg = (b"From: owner@agents.example\r\n"
       b"To: assistant@agents.example\r\n"
       b"Subject: Fixture\r\n"
       b"Date: Wed, 09 Dec 2026 07:30:00 +0000\r\n"
       b"Message-ID: <fixture@agents.example>\r\n"
       b"\r\n"
       b"This is the  DKIM fixture.  \r\n")
dns = lambda name, timeout=5: txt.encode() if name == b"fixture._domainkey.agents.example." else None
def check(m):
    try: return dkim.DKIM(m).verify(dnsfunc=dns)
    except dkim.ValidationError as e: return "fail (" + str(e).split(" (")[0] + ")"
for c in (b"relaxed", b"simple"):
    sig = dkim.sign(msg, b"fixture", b"agents.example", priv, canonicalize=(c, c),
                    include_headers=[b"from", b"to", b"subject", b"date", b"message-id"])
    signed = sig + msg
    open(f"/out/{c.decode()}.eml", "wb").write(signed)
    print(c.decode(), "verify:", check(signed))
    print(c.decode(), "one body byte changed:", check(signed.replace(b"DKIM fixture.", b"DKIM fixturE.")))
    print(c.decode(), "To changed:", check(signed.replace(b"To: assistant@", b"To: someone@")))
    print(c.decode(), "space collapsed in body:", check(signed.replace(b"the  DKIM", b"the DKIM")))
print("dkimpy", md.version("dkimpy"), "cryptography", md.version("cryptography"), "python", sys.version.split()[0])
