"""2026-12-04 — signing certificates of the team via the App Store Connect API (key from the repo secrets, never printed).

`list`: prints type, display name, platform, expiry and the last 6 characters of the id — nothing secret.
`snapshot <file>` / `prune-new <file>` (TestFlight workflow): remembers the ids before the archive and afterwards
revokes only a «Created via API» development certificate that THIS run created — so CI never piles them up again.
`prune-ci`: revokes ONLY development certificates that Xcode created on a CI runner through the API key
(display name «Created via API»); every other certificate (Lino's Macs, distribution) stays untouched. Needed because
every fresh GitHub runner creates one and Apple stops at the maximum («Choose a certificate to revoke»).
"""
import sys

sys.path.insert(0, ".github/asc")
from testflight_status import call  # noqa: E402

DEV_TYPES = {"DEVELOPMENT", "IOS_DEVELOPMENT"}


def certs():
    st, res = call("GET", "/certificates?limit=200")
    if st != 200:
        print(f"certificates: {st} {res.get('error', '')}")
        sys.exit(1)
    return res.get("data", [])


def show(items):
    for c in items:
        a = c["attributes"]
        print(f"{a.get('certificateType'):<22} {a.get('displayName') or a.get('name')!s:<32} {a.get('platform')!s:<6} "
              f"expires {str(a.get('expirationDate'))[:10]} id …{c['id'][-6:]}")


def is_ci(c) -> bool:
    a = c["attributes"]
    return a.get("certificateType") in DEV_TYPES and (a.get("displayName") or "").strip() == "Created via API"


def main() -> int:
    mode = sys.argv[1] if len(sys.argv) > 1 else "list"
    items = certs()
    if mode == "snapshot":
        open(sys.argv[2], "w").write("\n".join(c["id"] for c in items))
        print(f"{len(items)} certificates before the build")
        return 0
    if mode == "prune-new":
        before = set(open(sys.argv[2]).read().split())
        new = [c for c in items if c["id"] not in before and is_ci(c)]
        for c in new:
            st, _ = call("DELETE", f"/certificates/{c['id']}")
            print(f"revoked this run's CI development certificate …{c['id'][-6:]} → {st}")
        print(f"{len(new)} new CI certificates, {len(items) - len(new)} left")
        return 0
    print(f"{len(items)} certificates")
    show(items)
    if mode != "prune-ci":
        return 0
    ci = [c for c in items if c["attributes"].get("certificateType") in DEV_TYPES
          and (c["attributes"].get("displayName") or "").strip() == "Created via API"]
    print(f"revoking {len(ci)} CI development certificates («Created via API»)")
    bad = 0
    for c in ci:
        st, res = call("DELETE", f"/certificates/{c['id']}")
        print(f"  …{c['id'][-6:]} → {st} {res.get('error', '') if isinstance(res, dict) else ''}")
        bad += st not in (200, 204)
    print(f"{len(certs())} certificates left")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
