# ---------------------------------------------------------------
# views/patient.py  -  the patient's screen.
# patient_id comes from the logged-in user, so a patient only ever sees
# and changes THEIR OWN data. Only calls functions from patient_logic.py.
# ---------------------------------------------------------------
from datetime import date

import streamlit as st

import patient_logic as pl
import ui

user = ui.require_role("PATIENT")
patient_id = user["patient_id"]
if patient_id is None:
    st.error("This login is not linked to a patient record. Please contact reception.")
    st.stop()

ui.page_header(f'Hello, {user["full_name"].split()[0]}', date.today().strftime("%A, %d %B %Y"))
ui.show_flash()

tab_today, tab_book, tab_appts, tab_notes = st.tabs(["Today", "Book", "My appointments", "Notifications"])


# ===================================================================== today
def status_line(row):
    status = row["token_status"]
    if status == "WAITING":
        if row["queue_position"] == 1:
            return "You are next. Please stay close to the consultation room."
        line = f'You are number {row["queue_position"]} in line'
        if row["est_wait_minutes"] is not None:
            line += f' · about {row["est_wait_minutes"]} min'
        return line
    return {"CALLED": "Please go to the consultation room now.",
            "IN_PROGRESS": "You are with the doctor.",
            "SKIPPED": "You were skipped. Please speak to reception."}.get(status, ui.STATUS.get(status, (status,))[0])


@st.fragment(run_every=15)          # this block refreshes by itself every 15 seconds
def live_status():
    ok, rows = ui.act(pl.get_my_queue_status, patient_id)
    if not rows:
        ui.empty_state("You are not in a queue right now",
                       "After you check in at reception, your token and waiting time appear here.")
        return
    for r in rows:
        ui.ticket(r["token_text"], f'{r["doctor_name"]} · {r["department_name"]}', status_line(r))
    st.caption("This page updates every 15 seconds.")


with tab_today:
    ok, mine = ui.act(pl.get_my_appointments, patient_id)
    mine = mine or []
    due_today = [a for a in mine if a["appointment_date"] == date.today() and a["appointment_status"] == "BOOKED"]
    if due_today:
        st.info("You have a booking today. Show your name at reception to check in and get your token.")
        ui.html_table(due_today, [("Time", "appointment_time"), ("Doctor", "doctor_name"),
                                  ("Department", "department_name")])
    live_status()


# ====================================================================== book
with tab_book:
    st.subheader("Book an appointment")
    schedule_id, time_text = ui.slot_picker("pb")
    if st.button("Book appointment", type="primary", key="pb_go", disabled=not (schedule_id and time_text)):
        ok, _ = ui.act(pl.book_appointment, patient_id, schedule_id, time_text)
        if ok:
            ui.flash(f"Your appointment is booked for {time_text}.")
            st.rerun()


# ============================================================== appointments
with tab_appts:
    ok, mine = ui.act(pl.get_my_appointments, patient_id)
    mine = mine or []
    today = date.today()
    upcoming = [a for a in mine if a["appointment_status"] in ("BOOKED", "CHECKED_IN") and a["appointment_date"] >= today]
    past = [a for a in mine if a not in upcoming]

    columns = [("Date", lambda r: ui.fmt_date(r["appointment_date"])), ("Time", "appointment_time"),
               ("Doctor", "doctor_name"), ("Department", "department_name"),
               ("Status", lambda r: ui.pill(r["appointment_status"])), ("Token", "token_text")]

    st.subheader("Upcoming")
    ui.html_table(upcoming, columns, "No upcoming appointments", "Book one in the Book tab.")

    cancellable = [a for a in upcoming if a["appointment_status"] == "BOOKED"]
    if cancellable:
        with st.expander("Cancel an appointment"):
            by_id = {a["appointment_id"]: a for a in cancellable}
            appt_id = st.selectbox("Appointment", list(by_id), key="pc_pick",
                                   format_func=lambda i, by_id=by_id:
                                   f'{ui.fmt_date(by_id[i]["appointment_date"])} {by_id[i]["appointment_time"]} · {by_id[i]["doctor_name"]}')
            reason = st.text_input("Reason for cancelling", key="pc_reason")
            if st.button("Cancel appointment", key="pc_go"):
                ok, _ = ui.act(pl.cancel_my_appointment, patient_id, appt_id, reason)
                if ok:
                    ui.flash("Your appointment was cancelled.")
                    st.rerun()

    st.subheader("History")
    ui.html_table(past, columns + [("Reason", "cancel_reason")], "No past appointments",
                  "Completed and cancelled visits will show here.")


# ============================================================== notifications
with tab_notes:
    ok, notes = ui.act(pl.get_my_notifications, patient_id)
    ui.html_table(notes or [], [
        ("When", lambda r: ui.esc(r["created_at"].strftime("%d %b, %H:%M") if r["created_at"] else None)),
        ("Type", lambda r: ui.pill(r["notification_type"])),
        ("Message", "message"),
    ], "No notifications yet", "Booking confirmations and changes from the hospital will show here.")
