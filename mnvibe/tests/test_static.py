"""Static files survive collectstatic."""

import re
from pathlib import Path

CSS = Path(__file__).resolve().parent.parent / "core" / "static" / "css" / "site.css"
COMPOSE = Path(__file__).resolve().parent.parent.parent / "docker-compose.yml"


def test_inline_svgs_hold_no_url_for_collectstatic_to_rewrite():
    """The manifest storage rewrites every url(...) in CSS, even inside a data: URI,
    which breaks the rule; inside one, write url( as u%72l(."""
    for uri in re.findall(r'url\("(data:[^"]*)"\)', CSS.read_text(encoding="utf-8")):
        assert "url(" not in uri, uri[:80]


def test_job_containers_see_the_static_manifest():
    """Emails rendered by the scheduler and worker use {% static %}, which outside dev
    needs collectstatic's manifest, so both mount the static volume."""
    services = re.split(r"\n  (?=[a-z])", COMPOSE.read_text(encoding="utf-8").split("\nservices:", 1)[1])
    for name in ("worker", "scheduler"):
        (service,) = [s for s in services if s.startswith(f"{name}:")]
        assert "- static:/app/staticfiles" in service, name
