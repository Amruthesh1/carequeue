# ---------------------------------------------------------------
# config.py  -  the MySQL login details.
#
# The details are read from  .streamlit/secrets.toml  (see secrets.toml.example)
# so the password is never written inside the code.
# On Streamlit Community Cloud the same details go into the app's "Secrets" box.
# If nothing is found, the local defaults below are used.
# ---------------------------------------------------------------
import tomllib
from pathlib import Path


def _load_secrets():
    file = Path(__file__).parent / ".streamlit" / "secrets.toml"
    if file.exists():
        return tomllib.loads(file.read_text(encoding="utf-8")).get("mysql", {})
    try:                                    # running on Streamlit Cloud
        import streamlit as st
        return dict(st.secrets["mysql"])
    except Exception:
        return {}


_mysql = _load_secrets()

HOST = _mysql.get("host", "localhost")
PORT = int(_mysql.get("port", 3306))       # int() so "3306" typed as text also works
USER = _mysql.get("user", "root")
PASSWORD = _mysql.get("password", "")      # never type a real password here
DATABASE = _mysql.get("database", "hospital_queue_db")