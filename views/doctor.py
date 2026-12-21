# ---------------------------------------------------------------
# views/doctor.py  -  the doctor's screen.
# Only calls functions from doctor_logic.py (no SQL here).
# doctor_id comes from the logged-in user, never from the screen.
# ---------------------------------------------------------------
from datetime import date

import streamlit as st

import doctor_logic as dl
import ui

user = ui.require_role("DOCTOR")
uid, doctor_id = user["user_id"], user["doctor_id"]
if doctor_id is None:
    st.error("This login is not linked to a doctor record. Ask an administrator.")
    st.stop()

ui.page_header("Doctor desk", f'{user["full_name"]} · {date.today():%A, %d %B %Y}')
ui.show_flash()


def do(function, message, *args):
    """Run an action; on success show the message after the page reloads."""
    ok, result = ui.act(function, *args)
    if ok:
        ui.flash(message)
        st.rerun()
    return result


tab_queue, tab_history, tab_schedule = st.tabs(["Today's queue", "Past consultations", "My schedule"])

# ============================================================== today's queue
with tab_queue:
    top_left, top_right = st.columns([4, 1])
    if top_right.button("Refresh", icon=":material/refresh:"):
        st.rerun()

    ok, queue = ui.act(dl.get_my_queue, doctor_id)
    queue = queue or []

    if not queue:
        ui.empty_state("No queue yet today", "Patients appear here after reception checks them in.")
    else:
        def count(*statuses):
            return sum(1 for r in queue if r["token_status"] in statuses)

        urgent = sum(1 for r in queue if r["token_status"] == "WAITING" and r["priority"] == 1)
        ui.stat_row([("Waiting", count("WAITING"), ""), ("Seen today", count("COMPLETED"), ""),
                     ("Skipped", count("SKIPPED"), ""),
                     ("Emergencies waiting", urgent, "alert" if urgent else "")])

        queue_id, queue_status = queue[0]["queue_id"], queue[0]["queue_status"]
        top_left.markdown(f"Your queue is {ui.pill(queue_status)}", unsafe_allow_html=True)

        # ---------------------------------------------------- current patient
        inside = next((r for r in queue if r["token_status"] == "IN_PROGRESS"), None)
        called = next((r for r in queue if r["token_status"] == "CALLED"), None)

        with st.container(border=True):
            if inside:
                st.markdown(f'**With you now** &nbsp; {ui.token_cell(inside)} &nbsp; {ui.esc(inside["patient_name"])}',
                            unsafe_allow_html=True)
                notes = st.text_area("Consultation notes", key=f'notes_{inside["token_id"]}', height=140,
                                     placeholder="Diagnosis, advice, prescriptions...")
                if st.button("Finish consultation", type="primary", key="finish"):
                    do(dl.finish_consultation, "Consultation saved.", inside["token_id"], doctor_id, notes, uid)
            elif called:
                st.markdown(f'**Called** &nbsp; {ui.token_cell(called)} &nbsp; {ui.esc(called["patient_name"])}',
                            unsafe_allow_html=True)
                b1, b2, b3 = st.columns(3)
                if b1.button("Start consultation", type="primary", key="start"):
                    do(dl.start_consultation, "Consultation started.", called["token_id"], doctor_id, uid)
                if b2.button("Skip for now", key="skip"):
                    do(dl.skip_patient, "Patient skipped. You can recall them later.", called["token_id"], doctor_id, uid)
                if b3.button("Mark no-show", key="noshow"):
                    do(dl.mark_no_show, "Marked as no-show.", called["token_id"], doctor_id, uid)
            else:
                st.markdown("**No patient with you.**")
                if st.button("Call next patient", type="primary", key="next"):
                    ok, nxt = ui.act(dl.call_next_patient, doctor_id, uid)
                    if ok and nxt is None:
                        st.info("No one is waiting right now.")
                    elif ok:
                        ui.flash(f'Called {nxt["token_text"]} · {nxt["patient_name"]}.')
                        st.rerun()

        # ------------------------------------------------------- queue table
        ui.html_table(queue, [
            ("Token", ui.token_cell),
            ("Patient", "patient_name"),
            ("Reason", lambda r: ui.esc(r["priority_reason"]) if r["priority"] == 1 else "—"),
            ("Status", lambda r: ui.pill(r["token_status"])),
            ("Place", lambda r: f'#{r["queue_position"]}' if r["queue_position"] else "—"),
            ("Est. wait", lambda r: f'{r["est_wait_minutes"]} min' if r["est_wait_minutes"] is not None else "—"),
            ("Checked in", lambda r: ui.fmt_clock(r["check_in_time"])),
        ])

        # ------------------------------------------------------ other actions
        left, right = st.columns(2, gap="large")
        with left:
            st.subheader("Skipped patients")
            skipped = [r for r in queue if r["token_status"] == "SKIPPED"]
            if not skipped:
                st.caption("No one is skipped.")
            else:
                by_id = {r["token_id"]: r for r in skipped}
                token_id = st.selectbox("Patient", list(by_id), key="sk_pick",
                                        format_func=lambda i, by_id=by_id: f'{by_id[i]["token_text"]} · {by_id[i]["patient_name"]}')
                b1, b2 = st.columns(2)
                if b1.button("Recall", key="sk_recall"):
                    do(dl.recall_patient, "Patient recalled.", token_id, doctor_id, uid)
                if b2.button("Mark no-show", key="sk_noshow"):
                    do(dl.mark_no_show, "Marked as no-show.", token_id, doctor_id, uid)

        with right:
            st.subheader("Mark an emergency")
            waiting = [r for r in queue if r["token_status"] == "WAITING" and r["priority"] != 1]
            if not waiting:
                st.caption("No waiting patients to move up.")
            else:
                by_id = {r["token_id"]: r for r in waiting}
                token_id = st.selectbox("Patient", list(by_id), key="em_pick",
                                        format_func=lambda i, by_id=by_id: f'{by_id[i]["token_text"]} · {by_id[i]["patient_name"]}')
                reason = st.text_input("Emergency reason", key="em_reason")
                if st.button("Move to front", key="em_go"):
                    do(dl.make_emergency, "Patient moved to the front.", token_id, doctor_id, reason, uid)

        st.subheader("Your queue")
        b1, b2, _ = st.columns([1, 1, 3])
        if b1.button("Pause", disabled=queue_status != "OPEN", key="q_pause"):
            do(dl.change_my_queue_status, "Queue paused. No new patients are called.", doctor_id, queue_id, "OPEN", "PAUSED", uid)
        if b2.button("Reopen", disabled=queue_status != "PAUSED", key="q_open"):
            do(dl.change_my_queue_status, "Queue reopened.", doctor_id, queue_id, "PAUSED", "OPEN", uid)
        st.caption("Reception closes the queue at the end of the day.")

# ========================================================= past consultations
with tab_history:
    ok, history = ui.act(dl.get_my_consultations, doctor_id)

    def length(r):
        if r["end_time"] is None:
            return "In progress"
        return f'{round((r["end_time"] - r["start_time"]).total_seconds() / 60)} min'

    ui.html_table(history or [], [
        ("Date", lambda r: ui.fmt_date(r["queue_date"])),
        ("Started", lambda r: ui.fmt_clock(r["start_time"])),
        ("Length", length),
        ("Notes", "consultation_notes"),
    ], "No consultations yet", "Finished consultations (last 50) will show here.")

# ================================================================= my schedule
with tab_schedule:
    ok, schedules = ui.act(dl.get_my_schedules, doctor_id)
    schedules = schedules or []
    ui.html_table(schedules, [
        ("Date", lambda r: ui.fmt_date(r["available_date"])),
        ("Hours", lambda r: f'{r["start_time"]} – {r["end_time"]}'),
        ("Status", lambda r: ui.pill(r["availability_status"])),
    ], "No upcoming working days", "An administrator adds your working days.")

    if schedules:
        st.subheader("Change availability")
        by_id = {s["schedule_id"]: s for s in schedules}
        schedule_id = st.selectbox("Day", list(by_id), key="sc_pick",
                                   format_func=lambda i, by_id=by_id: ui.fmt_date(by_id[i]["available_date"]))
        labels = {"AVAILABLE": "Available", "UNAVAILABLE": "Unavailable", "ON_LEAVE": "On leave"}
        status = st.radio("Status", list(labels), format_func=labels.get, horizontal=True, key="sc_status",
                          index=list(labels).index(by_id[schedule_id]["availability_status"]))
        st.caption("Patients already booked on a day you switch off are moved by reception.")
        if st.button("Save availability", type="primary", key="sc_go"):
            do(dl.set_my_availability, "Availability updated.", doctor_id, schedule_id, status, uid)
