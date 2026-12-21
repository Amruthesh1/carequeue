# ---------------------------------------------------------------
# ui.py  -  the shared look of the app and small helpers used by every page.
# Change APP_NAME or the colours in CSS (the :root block) to re-brand everything.
# ---------------------------------------------------------------
import html
from datetime import date, datetime

import streamlit as st

import scheduling
from database import error_message

APP_NAME = "CareQueue"

ROLE_LABEL = {"PATIENT": "Patient", "DOCTOR": "Doctor", "RECEPTIONIST": "Reception", "ADMIN": "Admin"}

# status -> (label shown on screen, colour name)
STATUS = {
    "WAITING": ("Waiting", "amber"), "CALLED": ("Called", "blue"), "IN_PROGRESS": ("With doctor", "teal"),
    "COMPLETED": ("Completed", "grey"), "SKIPPED": ("Skipped", "orange"), "NO_SHOW": ("No-show", "grey"),
    "CANCELLED": ("Cancelled", "grey"), "EXPIRED": ("Expired", "grey"),
    "BOOKED": ("Booked", "blue"), "CHECKED_IN": ("Checked in", "teal"), "NOT_SEEN": ("Not seen", "orange"),
    "OPEN": ("Open", "teal"), "PAUSED": ("Paused", "amber"), "CLOSED": ("Closed", "grey"),
    "EMERGENCY": ("Emergency", "red"), "ACTIVE": ("Active", "teal"), "INACTIVE": ("Inactive", "grey"),
    "AVAILABLE": ("Available", "teal"), "UNAVAILABLE": ("Unavailable", "orange"), "ON_LEAVE": ("On leave", "amber"),
    "RESCHEDULED": ("Rescheduled", "orange"),
}

CSS = """
<style>
@import url('https://fonts.googleapis.com/css2?family=Plus+Jakarta+Sans:wght@400;500;600;700;800&display=swap');
:root{
  --ink:#12303A; --muted:#5B7480; --line:#DDE5E8; --surface:#FFFFFF; --bg:#F4F7F8;
  --teal:#0E7C7B; --teal-soft:#DCF2F0; --amber:#9A5B00; --amber-soft:#FCEFD2;
  --blue:#1D5FA8; --blue-soft:#E1EDFA; --orange:#B24A12; --orange-soft:#FDE6D8;
  --red:#B42318; --red-soft:#FDE4E1; --grey:#52656E; --grey-soft:#EAEFF1;
}
.stApp, .stApp p, .stApp h1, .stApp h2, .stApp h3, .stApp h4, .stApp label,
.stApp input, .stApp textarea, .stApp button, [data-baseweb="tab"], [data-baseweb="select"] {
  font-family:'Plus Jakarta Sans', sans-serif;
}
.stApp { background:var(--bg); }
#MainMenu, footer { visibility:hidden; }
[data-testid="stHeader"] { background:transparent; }
.block-container { padding-top:2rem; padding-bottom:4rem; max-width:1200px; }
[data-testid="stSidebar"] { background:var(--surface); border-right:1px solid var(--line); }

/* page heading */
.ph h1 { font-size:1.9rem; font-weight:800; letter-spacing:-.02em; margin:0; color:var(--ink); padding:0; }
.ph p  { color:var(--muted); margin:.2rem 0 1.4rem; font-size:.98rem; }

/* buttons, tabs */
.stButton > button, .stFormSubmitButton > button { border-radius:8px; font-weight:600; }
.stFormSubmitButton > button { width:100%; }
.stTabs [data-baseweb="tab-list"] { gap:.25rem; border-bottom:1px solid var(--line); }
.stTabs [data-baseweb="tab"] { font-weight:600; padding:.65rem 1rem; }

/* number tiles */
.stats { display:grid; grid-template-columns:repeat(auto-fit,minmax(150px,1fr)); gap:.8rem; margin:.4rem 0 1.2rem; }
.stat { background:var(--surface); border:1px solid var(--line); border-radius:12px; padding:.9rem 1.1rem; }
.stat-v { font-size:1.9rem; font-weight:800; line-height:1.1; color:var(--ink); font-variant-numeric:tabular-nums; }
.stat-l { color:var(--muted); font-size:.85rem; margin-top:.2rem; }
.stat.alert { background:var(--red-soft); border-color:#F3C2BC; }
.stat.alert .stat-v { color:var(--red); }

/* pills */
.pill { display:inline-block; padding:2px 10px; border-radius:999px; font-size:.78rem; font-weight:600; white-space:nowrap; }
.pill-amber{background:var(--amber-soft);color:var(--amber)} .pill-blue{background:var(--blue-soft);color:var(--blue)}
.pill-teal{background:var(--teal-soft);color:var(--teal)}   .pill-orange{background:var(--orange-soft);color:var(--orange)}
.pill-red{background:var(--red-soft);color:var(--red)}      .pill-grey{background:var(--grey-soft);color:var(--grey)}

/* one card per doctor: the left edge colour shows the queue status */
.board { display:grid; grid-template-columns:repeat(auto-fill,minmax(250px,1fr)); gap:.8rem; margin:.4rem 0 1.4rem; }
.dcard { background:var(--surface); border:1px solid var(--line); border-left:5px solid var(--teal); border-radius:12px; padding:1rem 1.1rem; }
.dcard.paused { border-left-color:#D99A1E; } .dcard.closed { border-left-color:#AAB9BF; }
.dcard-top { display:flex; justify-content:space-between; align-items:flex-start; gap:.5rem; }
.dcard-name { font-weight:700; color:var(--ink); }
.dcard-dep { color:var(--muted); font-size:.85rem; }
.dcard-now { font-size:1.7rem; font-weight:800; letter-spacing:.03em; color:var(--ink); margin:.7rem 0 .1rem; font-variant-numeric:tabular-nums; }
.dcard-now.idle { color:#9DB0B8; }
.dcard-foot { color:var(--muted); font-size:.85rem; }

/* tables */
.tbl-wrap { background:var(--surface); border:1px solid var(--line); border-radius:12px; overflow-x:auto; margin:.4rem 0 1rem; }
.tbl { width:100%; border-collapse:collapse; font-size:.92rem; }
.tbl th { text-align:left; background:#EFF4F5; color:var(--muted); font-weight:600; font-size:.82rem; padding:.65rem 1rem; white-space:nowrap; }
.tbl td { padding:.65rem 1rem; border-top:1px solid var(--line); color:var(--ink); vertical-align:middle; }
.tbl td.tok { font-weight:700; letter-spacing:.02em; white-space:nowrap; }

/* empty states */
.empty { background:var(--surface); border:1px dashed #C3D0D5; border-radius:12px; padding:1.6rem; text-align:center; margin:.4rem 0 1rem; }
.empty b { color:var(--ink); display:block; margin-bottom:.2rem; }
.empty span { color:var(--muted); font-size:.92rem; }

/* the token ticket shown after check-in */
.ticket { background:var(--teal-soft); border:2px dashed var(--teal); border-radius:14px; padding:1.1rem 1.4rem; margin:.4rem 0 1.2rem;
          display:flex; align-items:center; justify-content:space-between; gap:1rem; flex-wrap:wrap; }
.ticket-num { font-size:2.6rem; font-weight:800; letter-spacing:.05em; color:var(--teal); line-height:1; font-variant-numeric:tabular-nums; }
.ticket-who { font-weight:700; color:var(--ink); }
.ticket-sub { color:var(--muted); font-size:.9rem; }

/* sign-in screen and sidebar */
.stApp .brand { background:var(--ink); border-radius:16px; padding:2.6rem 2.4rem; min-height:540px; }
.stApp .brand, .stApp .brand * { color:#fff !important; }
.stApp .brand .brand-name { font-weight:800; font-size:1.15rem; letter-spacing:.01em; color:#7FD6D2 !important; }
.stApp .brand h1 { font-size:2.5rem; font-weight:800; line-height:1.1; letter-spacing:-.025em; margin:3.2rem 0 1.6rem; padding:0; }
.stApp .brand p { font-size:1rem; line-height:1.55; margin:0 0 .9rem; opacity:.88; }
.usercard { border:1px solid var(--line); border-radius:12px; padding:.8rem 1rem; margin-bottom:.6rem; }
.usercard .uname { font-weight:700; color:var(--ink); margin-bottom:.3rem; }
@media (prefers-reduced-motion:reduce){ *{ transition:none !important; animation:none !important; } }
</style>
"""


def inject_css():
    st.markdown(CSS, unsafe_allow_html=True)


# ------------------------------------------------------------- text helpers
def esc(value):
    """Safe text for HTML. Empty values show as a dash."""
    if value is None or value == "":
        return "—"
    return html.escape(str(value))


def fmt_date(value):
    if isinstance(value, datetime):
        return value.strftime("%a %d %b")
    if isinstance(value, date):
        return value.strftime("%a %d %b")
    return esc(value)


def fmt_clock(value):
    if isinstance(value, datetime):
        return value.strftime("%H:%M")
    return esc(value)


def pill(status):
    label, colour = STATUS.get(status, (str(status).replace("_", " ").title(), "grey"))
    return f'<span class="pill pill-{colour}">{html.escape(label)}</span>'


# ------------------------------------------------------------- page pieces
def page_header(title, subtitle=""):
    st.markdown(f'<div class="ph"><h1>{html.escape(title)}</h1><p>{html.escape(subtitle)}</p></div>',
                unsafe_allow_html=True)


def stat_row(items):
    """items = [(label, number, tone)]  tone is "" or "alert"."""
    cells = "".join(f'<div class="stat {tone}"><div class="stat-v">{value}</div>'
                    f'<div class="stat-l">{html.escape(label)}</div></div>' for label, value, tone in items)
    st.markdown(f'<div class="stats">{cells}</div>', unsafe_allow_html=True)


def empty_state(title, hint=""):
    st.markdown(f'<div class="empty"><b>{html.escape(title)}</b><span>{html.escape(hint)}</span></div>',
                unsafe_allow_html=True)


def html_table(rows, columns, empty_title="Nothing to show", empty_hint=""):
    """columns = [(heading, key_or_function)].
    A key shows that value as plain text. A function gets the row and returns safe HTML."""
    if not rows:
        empty_state(empty_title, empty_hint)
        return
    head = "".join(f"<th>{html.escape(name)}</th>" for name, _ in columns)
    body = ""
    for row in rows:
        cells = ""
        for _, how in columns:
            cells += "<td>" + (how(row) if callable(how) else esc(row.get(how))) + "</td>"
        body += f"<tr>{cells}</tr>"
    st.markdown(f'<div class="tbl-wrap"><table class="tbl"><thead><tr>{head}</tr></thead>'
                f'<tbody>{body}</tbody></table></div>', unsafe_allow_html=True)


def token_cell(row):
    """Token number, plus a red Emergency pill for priority patients."""
    extra = " " + pill("EMERGENCY") if row.get("priority") == 1 else ""
    return f'<span class="tok">{esc(row.get("token_text"))}</span>{extra}'


def ticket(token_text, patient, detail=""):
    st.markdown(f'<div class="ticket"><div><div class="ticket-who">{html.escape(patient)}</div>'
                f'<div class="ticket-sub">{html.escape(detail)}</div></div>'
                f'<div class="ticket-num">{html.escape(token_text)}</div></div>', unsafe_allow_html=True)


# ------------------------------------------------------- messages and actions
def flash(message):
    """Show a green message after the page reloads."""
    st.session_state["flash"] = message


def show_flash():
    message = st.session_state.pop("flash", None)
    if message:
        st.success(message)


def act(function, *args, **kwargs):
    """Run one backend action. Returns (True, result) or (False, None) after
    showing a friendly red message (database.error_message turns errors into plain text)."""
    try:
        return True, function(*args, **kwargs)
    except Exception as error:
        st.error(error_message(error))
        return False, None


def require_role(*roles):
    """Stop the page unless the logged-in user has one of these roles. Returns the user."""
    user = st.session_state.get("user")
    if user is None or user["role"] not in roles:
        st.error("You do not have access to this page.")
        st.stop()
    return user


# ------------------------------------------------- doctor / date / time picker
def doctor_label(d):
    return f'{d["doctor_name"]} · {d["department_name"]}'


def slot_picker(key):
    """Doctor -> date -> free time. Returns (schedule_id, time_text); either may be None."""
    schedules = scheduling.get_available_schedules()
    if not schedules:
        empty_state("No open days to book", "Doctors have no available days right now. Please check again later.")
        return None, None
    doctors = {}
    for s in schedules:
        doctors.setdefault(s["doctor_id"], doctor_label(s))
    c1, c2 = st.columns(2)
    doctor_id = c1.selectbox("Doctor", list(doctors), format_func=doctors.get, key=f"{key}_doc")
    days = {s["schedule_id"]: s for s in schedules if s["doctor_id"] == doctor_id}
    schedule_id = c2.selectbox("Date", list(days), format_func=lambda i, days=days: fmt_date(days[i]["available_date"]),
                               key=f"{key}_day")
    try:
        free = scheduling.get_free_slots(schedule_id)
    except Exception as error:
        st.error(error_message(error))
        return None, None
    if not free:
        st.warning("Every time on this day is taken. Pick another date.")
        return schedule_id, None
    time_text = st.pills("Time", free, selection_mode="single", key=f"{key}_time")
    return schedule_id, time_text
