# ---------------------------------------------------------------
# views/admin.py  -  the administrator's screen.
# Only calls functions from admin_logic.py (no SQL here).
# Records are never deleted: users are switched off instead.
# ---------------------------------------------------------------
from datetime import date, time

import pandas as pd
import streamlit as st

import admin_logic as al
import ui

user = ui.require_role("ADMIN")
uid = user["user_id"]

ui.page_header("Administration", date.today().strftime("%A, %d %B %Y"))
ui.show_flash()

tab_over, tab_users, tab_docs, tab_sched, tab_set, tab_audit = st.tabs(
    ["Overview", "Users", "Doctors & departments", "Schedules", "Settings", "Audit log"])

TEAL, AMBER, RED, GREY = "#0E7C7B", "#D99A1E", "#B42318", "#AAB9BF"


def done(message):
    ui.flash(message)
    st.rerun()


# ================================================================== overview
with tab_over:
    ok, daily = ui.act(al.get_daily_summary)
    daily = daily or []
    today_row = next((r for r in daily if r["visit_date"] == date.today()), {})
    ui.stat_row([("Appointments today", today_row.get("total_appointments", 0), ""),
                 ("Walk-ins today", today_row.get("walk_ins", 0), ""),
                 ("Completed today", today_row.get("completed", 0), ""),
                 ("Cancelled or no-show", today_row.get("cancelled", 0) + today_row.get("no_shows", 0), "")])

    left, right = st.columns(2, gap="large")
    with left:
        st.subheader("Visits by day")
        if daily:
            df = pd.DataFrame([{"Date": r["visit_date"].strftime("%d %b"), "Completed": r["completed"],
                                "Cancelled": r["cancelled"], "No-show": r["no_shows"]} for r in reversed(daily)])
            st.bar_chart(df.set_index("Date"), color=[TEAL, AMBER, RED])
        else:
            ui.empty_state("No visits yet", "Daily numbers appear after the first appointments.")
    with right:
        st.subheader("Average waiting time (minutes)")
        ok, waits = ui.act(al.get_waiting_times)
        waits = [w for w in (waits or []) if w["avg_wait_minutes"] is not None]
        if waits:
            df = pd.DataFrame(waits).groupby("doctor_name")["avg_wait_minutes"].mean().round(1)
            st.bar_chart(df, color=TEAL)
        else:
            ui.empty_state("No waiting times yet", "They appear once patients have been called.")

    st.subheader("Doctor workload")
    ok, stats = ui.act(al.get_doctor_stats)
    stats = stats or []
    if stats:
        df = pd.DataFrame([{"Doctor": r["doctor_name"], "Appointments": r["total_appointments"],
                            "Completed": r["completed"]} for r in stats])
        st.bar_chart(df.set_index("Doctor"), color=[GREY, TEAL])
    ui.html_table(stats, [("Doctor", "doctor_name"), ("Department", "department_name"),
                          ("Appointments", "total_appointments"), ("Completed", "completed"),
                          ("No-shows", "no_shows"), ("Avg. consultation", lambda r: f'{r["avg_consultation_minutes"]} min'
                                                     if r["avg_consultation_minutes"] is not None else "—")],
                  "No doctors yet")


# ==================================================================== users
with tab_users:
    ok, users = ui.act(al.get_users)
    users = users or []
    ui.html_table(users, [
        ("Username", "username"), ("Name", "full_name"),
        ("Role", lambda r: ui.esc(ui.ROLE_LABEL.get(r["role"], r["role"]))),
        ("Status", lambda r: ui.pill("ACTIVE" if r["is_active"] else "INACTIVE")),
        ("Created", lambda r: ui.esc(r["created_at"].strftime("%d %b %Y") if r["created_at"] else None)),
    ])

    left, right = st.columns(2, gap="large")
    with left:
        st.subheader("Add reception or admin staff")
        with st.form("new_staff", clear_on_submit=True):
            full_name = st.text_input("Full name")
            username = st.text_input("Username")
            password = st.text_input("Password", type="password", help="At least 8 characters, with a letter and a digit")
            role = st.radio("Role", ["RECEPTIONIST", "ADMIN"], format_func=lambda r: ui.ROLE_LABEL[r], horizontal=True)
            if st.form_submit_button("Create user", type="primary"):
                ok, _ = ui.act(al.create_staff_user, username.strip(), password, full_name, role, uid)
                if ok:
                    done("User created.")
    with right:
        st.subheader("Manage an account")
        if users:
            by_id = {u["user_id"]: u for u in users}
            pick = st.selectbox("User", list(by_id), key="us_pick",
                                format_func=lambda i, by_id=by_id: f'{by_id[i]["username"]} · {by_id[i]["full_name"]}')
            active = bool(by_id[pick]["is_active"])
            if st.button("Switch off account" if active else "Switch on account", key="us_toggle"):
                ok, _ = ui.act(al.set_user_active, pick, not active, uid)
                if ok:
                    done("Account switched off." if active else "Account switched on.")
            with st.expander("Reset password"):
                new_pass = st.text_input("New password", type="password", key="us_newpass")
                if st.button("Save new password", key="us_reset"):
                    ok, _ = ui.act(al.reset_password, pick, new_pass, uid)
                    if ok:
                        done("Password changed.")


# ============================================================ doctors, depts
with tab_docs:
    ok, departments = ui.act(al.get_departments)
    departments = departments or []
    ok, doctors = ui.act(al.get_doctors)
    doctors = doctors or []

    st.subheader("Doctors")
    ui.html_table(doctors, [
        ("Code", "doctor_code"), ("Doctor", "doctor_name"), ("Department", "department_name"),
        ("Specialization", "specialization"), ("Minutes per patient", "consultation_duration"),
        ("Status", lambda r: ui.pill("ACTIVE" if r["is_active"] else "INACTIVE")),
    ], "No doctors yet")

    left, right = st.columns(2, gap="large")
    with left:
        st.subheader("Add a doctor")
        active_deps = {d["department_id"]: d["department_name"] for d in departments if d["is_active"]}
        with st.form("new_doctor", clear_on_submit=True):
            full_name = st.text_input("Full name", placeholder="Dr. Anita Rao")
            c1, c2 = st.columns(2)
            username = c1.text_input("Username")
            password = c2.text_input("Password", type="password")
            department_id = st.selectbox("Department", list(active_deps), format_func=active_deps.get)
            c3, c4 = st.columns(2)
            code = c3.text_input("Doctor code", placeholder="CAR3", help="2 to 6 capital letters or digits")
            minutes = c4.number_input("Minutes per patient", min_value=5, max_value=60, value=10, step=5)
            specialization = st.text_input("Specialization (optional)")
            if st.form_submit_button("Add doctor", type="primary"):
                ok, _ = ui.act(al.create_doctor, username.strip(), password, full_name, department_id,
                               code.strip().upper(), specialization, int(minutes), uid)
                if ok:
                    done("Doctor added. Add working days in the Schedules tab.")
    with right:
        st.subheader("Departments")
        ui.html_table(departments, [("Department", "department_name"), ("About", "description"),
                                    ("Status", lambda r: ui.pill("ACTIVE" if r["is_active"] else "INACTIVE"))])
        with st.form("new_department", clear_on_submit=True):
            name = st.text_input("Department name")
            description = st.text_input("Description (optional)")
            if st.form_submit_button("Add department"):
                ok, _ = ui.act(al.add_department, name, description, uid)
                if ok:
                    done("Department added.")


# ================================================================= schedules
with tab_sched:
    ok, schedules = ui.act(al.get_schedules)
    schedules = schedules or []
    ui.html_table(schedules, [
        ("Date", lambda r: ui.fmt_date(r["available_date"])), ("Doctor", "doctor_code"),
        ("Hours", lambda r: f'{r["start_time"]} – {r["end_time"]}'),
        ("Break", lambda r: f'{r["break_start"]} – {r["break_end"]}' if r["break_start"] else "—"),
        ("Status", lambda r: ui.pill(r["availability_status"])),
    ], "No upcoming schedules", "Add a working day below.")

    left, right = st.columns(2, gap="large")
    with left:
        st.subheader("Add a working day")
        if not doctors:
            st.caption("Add a doctor first.")
        else:
            doc_by_id = {d["doctor_id"]: d for d in doctors if d["is_active"]}
            doctor_id = st.selectbox("Doctor", list(doc_by_id), key="sc_doc",
                                     format_func=lambda i, m=doc_by_id: f'{m[i]["doctor_code"]} · {m[i]["doctor_name"]}')
            day = st.date_input("Date", min_value=date.today(), key="sc_date")
            c1, c2 = st.columns(2)
            start = c1.time_input("Starts", value=time(9, 0), step=900, key="sc_start")
            end = c2.time_input("Ends", value=time(13, 0), step=900, key="sc_end")
            with_break = st.checkbox("Add a break", key="sc_hasbreak")
            b_start = b_end = None
            if with_break:
                c3, c4 = st.columns(2)
                b_start = c3.time_input("Break starts", value=time(11, 0), step=900, key="sc_bs").strftime("%H:%M")
                b_end = c4.time_input("Break ends", value=time(11, 15), step=900, key="sc_be").strftime("%H:%M")
            if st.button("Add working day", type="primary", key="sc_add"):
                ok, _ = ui.act(al.create_schedule, doctor_id, day, start.strftime("%H:%M"), end.strftime("%H:%M"),
                               b_start, b_end, uid)
                if ok:
                    done("Working day added.")
    with right:
        st.subheader("Change a day's status")
        if schedules:
            by_id = {s["schedule_id"]: s for s in schedules}
            pick = st.selectbox("Day", list(by_id), key="ss_pick",
                                format_func=lambda i, by_id=by_id: f'{ui.fmt_date(by_id[i]["available_date"])} · {by_id[i]["doctor_code"]}')
            labels = {"AVAILABLE": "Available", "UNAVAILABLE": "Unavailable", "ON_LEAVE": "On leave"}
            status = st.radio("Status", list(labels), format_func=labels.get, horizontal=True, key="ss_status",
                              index=list(labels).index(by_id[pick]["availability_status"]))
            st.caption("Patients already booked on a day that is switched off are moved by reception.")
            if st.button("Save status", key="ss_go"):
                ok, _ = ui.act(al.set_schedule_status, pick, status, uid)
                if ok:
                    done("Status updated.")


# ================================================================== settings
with tab_set:
    ok, settings = ui.act(al.get_settings)
    settings = settings or []
    ui.html_table(settings, [("Setting", "setting_key"), ("Value", "setting_value"), ("What it does", "description")])
    if settings:
        by_key = {s["setting_key"]: s for s in settings}
        key = st.selectbox("Setting to change", list(by_key), key="st_pick")
        value = st.text_input("New value", value=by_key[key]["setting_value"], key=f"st_val_{key}")
        if st.button("Save setting", type="primary", key="st_go"):
            ok, _ = ui.act(al.update_setting, key, value, uid)
            if ok:
                done("Setting saved.")


# ================================================================ audit log
with tab_audit:
    st.caption("The last 100 changes made in the system.")
    ok, log = ui.act(al.get_audit_log)

    def change(r):
        old, new = (r["old_value"] or ""), (r["new_value"] or "")
        text = f'{old} → {new}' if old or new else ""
        return ui.esc(text[:90] + ("…" if len(text) > 90 else ""))

    ui.html_table(log or [], [
        ("When", lambda r: ui.esc(r["action_time"].strftime("%d %b %H:%M:%S") if r["action_time"] else None)),
        ("User", "user_id"), ("Action", "action"), ("Record", "record_id"),
        ("Description", "description"), ("Change", change),
    ], "No activity yet")
