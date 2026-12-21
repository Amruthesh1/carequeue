# ---------------------------------------------------------------
# views/reception.py  -  the reception desk screen.
# Only calls functions from reception_logic.py / scheduling.py (no SQL here).
# ---------------------------------------------------------------
from datetime import date

import streamlit as st

import reception_logic as rl
import scheduling
import ui
from database import error_message, get_rows

user = ui.require_role("RECEPTIONIST", "ADMIN")
uid = user["user_id"]


@st.cache_data(ttl=60)
def load_doctors():
    """Doctors who can take a walk-in today (they have an AVAILABLE schedule for today)."""
    return get_rows("SELECT DISTINCT l.doctor_id, l.doctor_code, l.doctor_name, l.department_name "
                    "FROM v_doctor_list l JOIN doctor_schedules s ON s.doctor_id = l.doctor_id "
                    "WHERE s.available_date = CURDATE() AND s.availability_status = 'AVAILABLE' "
                    "ORDER BY l.doctor_name")


def doctor_label(d):
    return f'{d["doctor_name"]} · {d["department_name"]}'


# ------------------------------------------------------------ small pickers
def patient_picker(key):
    """Search box + list. Returns the chosen patient (a dictionary) or None."""
    text = st.text_input("Find a patient", key=f"{key}_q", placeholder="Name or phone number")
    if not text.strip():
        st.caption("Type a name or phone number to search.")
        return None
    ok, found = ui.act(rl.search_patients, text)
    if not ok:
        return None
    if not found:
        st.info("No patient matches. Add them in the Patients tab first.")
        return None

    def label(p):
        return f'{p["full_name"]} · {p["date_of_birth"] or "no birth date"} · {p["phone"] or "no phone"}'

    by_id = {p["patient_id"]: p for p in found}
    chosen = st.selectbox("Select patient", list(by_id), format_func=lambda i, by_id=by_id: label(by_id[i]), key=f"{key}_sel")
    return by_id[chosen]


slot_picker = ui.slot_picker


def new_patient_fields(key):
    """The fields to register a patient. Returns (values, allowed_to_save)."""
    n = st.session_state.get(f"{key}_n", 0)          # changes after saving, which empties the fields
    k = f"{key}{n}"
    c1, c2 = st.columns(2)
    name = c1.text_input("Full name", key=f"{k}_name")
    phone = c2.text_input("Phone", key=f"{k}_phone")
    c3, c4, c5 = st.columns(3)
    dob = c3.date_input("Date of birth", value=None, min_value=date(1900, 1, 1), max_value=date.today(), key=f"{k}_dob")
    gender = c4.selectbox("Gender", ["UNKNOWN", "FEMALE", "MALE", "OTHER"], format_func=str.title, key=f"{k}_gender")
    email = c5.text_input("Email", key=f"{k}_email")
    address = st.text_input("Address", key=f"{k}_address")

    allowed = True
    if name.strip():
        try:
            similar = rl.find_similar_patients(name, dob, phone.replace(" ", "").replace("-", ""))
        except Exception:
            similar = []
        if similar:
            st.warning("A patient with the same name and birth date or phone already exists.")
            ui.html_table(similar, [("Name", "full_name"), ("Birth date", "date_of_birth"), ("Phone", "phone")])
            allowed = st.checkbox("This is a different person. Create a new record.", key=f"{k}_diff")
    values = dict(full_name=name, date_of_birth=dob, gender=gender, phone=phone, email=email, address=address)
    return values, allowed


def reset_fields(key):
    st.session_state[f"{key}_n"] = st.session_state.get(f"{key}_n", 0) + 1


def emergency_fields(key, default=False):
    emergency = st.toggle("Emergency (goes to the front of the queue)", value=default, key=f"{key}_em")
    reason = st.text_input("Emergency reason", key=f"{key}_why") if emergency else ""
    return emergency, reason


# ----------------------------------------------------------------- the page
ui.page_header("Reception desk", date.today().strftime("%A, %d %B %Y"))
ui.show_flash()

ticket = st.session_state.get("ticket")
if ticket:
    ui.ticket(ticket["token"], ticket["patient"], ticket["detail"])
    if st.button("Done, clear token"):
        del st.session_state["ticket"]
        st.rerun()

tab_queue, tab_checkin, tab_walkin, tab_book, tab_appts, tab_patients = st.tabs(
    ["Live queue", "Check-in", "Walk-in", "Book", "Appointments", "Patients"])


# ================================================================ live queue
with tab_queue:
    if st.button("Refresh", icon=":material/refresh:"):
        st.rerun()
    ok, queue = ui.act(rl.get_todays_queue)
    queue = queue or []

    def count(*statuses):
        return sum(1 for r in queue if r["token_status"] in statuses)

    urgent = sum(1 for r in queue if r["token_status"] == "WAITING" and r["priority"] == 1)
    ui.stat_row([("Waiting", count("WAITING"), ""), ("With doctor", count("CALLED", "IN_PROGRESS"), ""),
                 ("Completed", count("COMPLETED"), ""), ("Emergencies waiting", urgent, "alert" if urgent else "")])

    # one card per doctor
    doctors_today = {}
    for r in queue:
        doctors_today.setdefault(r["queue_id"], []).append(r)
    cards = ""
    for queue_id, rows in doctors_today.items():
        first = rows[0]
        now = next((r for r in rows if r["token_status"] == "IN_PROGRESS"), None) or \
              next((r for r in rows if r["token_status"] == "CALLED"), None)
        waiting = sum(1 for r in rows if r["token_status"] == "WAITING")
        now_html = (f'<div class="dcard-now">{ui.esc(now["token_text"])}</div>' if now
                    else '<div class="dcard-now idle">No one inside</div>')
        cards += (f'<div class="dcard {first["queue_status"].lower()}"><div class="dcard-top"><div>'
                  f'<div class="dcard-name">{ui.esc(first["doctor_name"])}</div>'
                  f'<div class="dcard-dep">{ui.esc(first["department_name"])}</div></div>'
                  f'{ui.pill(first["queue_status"])}</div>{now_html}'
                  f'<div class="dcard-foot">{waiting} waiting</div></div>')
    if cards:
        st.markdown(f'<div class="board">{cards}</div>', unsafe_allow_html=True)

    ui.html_table(queue, [
        ("Token", ui.token_cell),
        ("Patient", "patient_name"),
        ("Doctor", "doctor_name"),
        ("Status", lambda r: ui.pill(r["token_status"])),
        ("Place", lambda r: f'#{r["queue_position"]}' if r["queue_position"] else "—"),
        ("Est. wait", lambda r: f'{r["est_wait_minutes"]} min' if r["est_wait_minutes"] is not None else "—"),
        ("Checked in", lambda r: ui.fmt_clock(r["check_in_time"])),
    ], "The queue is empty", "Patients appear here once they check in or walk in.")

    left, right = st.columns(2, gap="large")
    with left:
        st.subheader("Change a patient's place")
        movable = [r for r in queue if r["token_status"] in ("WAITING", "SKIPPED")]
        if not movable:
            st.caption("No waiting or skipped patients.")
        else:
            by_id = {r["token_id"]: r for r in movable}
            token_id = st.selectbox("Patient", list(by_id), key="mv_token",
                                    format_func=lambda i, by_id=by_id: f'{by_id[i]["token_text"]} · {by_id[i]["patient_name"]}')
            reason = st.text_input("Emergency reason", key="mv_reason")
            b1, b2 = st.columns(2)
            if b1.button("Mark as emergency", key="mv_em"):
                ok, _ = ui.act(rl.make_emergency, token_id, reason, uid)
                if ok:
                    ui.flash("Patient moved to the front of the queue.")
                    st.rerun()
            if b2.button("Cancel token", key="mv_cancel"):
                ok, _ = ui.act(rl.cancel_token, token_id, uid)
                if ok:
                    ui.flash("Token cancelled.")
                    st.rerun()

    with right:
        st.subheader("Doctor queues")
        queues = {rows[0]["queue_id"]: rows[0] for rows in doctors_today.values()}
        if not queues:
            st.caption("No queue has started today.")
        else:
            queue_id = st.selectbox("Queue", list(queues), key="q_pick",
                                    format_func=lambda i, queues=queues: f'{queues[i]["doctor_name"]} ({ui.STATUS[queues[i]["queue_status"]][0]})')
            status = queues[queue_id]["queue_status"]
            b1, b2 = st.columns(2)
            if b1.button("Pause", disabled=status != "OPEN", key="q_pause"):
                ok, _ = ui.act(rl.pause_queue, queue_id, uid)
                if ok:
                    ui.flash("Queue paused.")
                    st.rerun()
            if b2.button("Reopen", disabled=status != "PAUSED", key="q_open"):
                ok, _ = ui.act(rl.reopen_queue, queue_id, uid)
                if ok:
                    ui.flash("Queue reopened.")
                    st.rerun()
            st.caption("Closing ends the day: waiting patients expire and unseen bookings become no-shows.")
            sure = st.checkbox("I want to close this queue", key="q_sure", disabled=status == "CLOSED")
            if st.button("Close queue for today", disabled=not sure or status == "CLOSED", key="q_close"):
                ok, _ = ui.act(rl.close_queue, queue_id, uid)
                if ok:
                    ui.flash("Queue closed.")
                    st.rerun()


# ================================================================== check-in
with tab_checkin:
    ok, booked = ui.act(rl.get_booked_today)
    booked = booked or []
    ui.html_table(booked, [
        ("Time", "appointment_time"), ("Patient", "patient_name"), ("Phone", "patient_phone"),
        ("Doctor", "doctor_name"), ("Department", "department_name"),
    ], "No bookings waiting", "Online bookings for today that have not checked in will show here.")
    if booked:
        by_id = {a["appointment_id"]: a for a in booked}
        appt_id = st.selectbox("Patient arriving", list(by_id), key="ci_appt",
                               format_func=lambda i, by_id=by_id: f'{by_id[i]["appointment_time"]} · {by_id[i]["patient_name"]} · {by_id[i]["doctor_name"]}')
        emergency, reason = emergency_fields("ci")
        if st.button("Check in and give token", type="primary", key="ci_go"):
            ok, token = ui.act(rl.check_in, appt_id, uid, emergency, reason)
            if ok:
                a = by_id[appt_id]
                st.session_state["ticket"] = {"token": token, "patient": a["patient_name"],
                                              "detail": f'{a["doctor_name"]} · {a["department_name"]}'}
                st.rerun()


# =================================================================== walk-in
with tab_walkin:
    kind = st.radio("Patient", ["Existing patient", "New patient", "Unidentified (emergency)"],
                    horizontal=True, key="wi_kind")
    patient = None
    new_values, allowed = None, True
    if kind == "Existing patient":
        patient = patient_picker("wi")
    elif kind == "New patient":
        new_values, allowed = new_patient_fields("wi_new")
    else:
        st.caption("Use this when the patient cannot give their details. A record named “Unidentified Patient” is created.")

    ok, doctors = ui.act(load_doctors)
    doctors = doctors or []
    doc_by_id = {d["doctor_id"]: d for d in doctors}
    if not doctors:
        st.warning("No doctor is working today, so walk-ins cannot be added. An administrator can add a schedule.")
    doctor_id = st.selectbox("Doctor", list(doc_by_id), format_func=lambda i, doc_by_id=doc_by_id: doctor_label(doc_by_id[i]), key="wi_doc")
    emergency, reason = emergency_fields("wi", default=kind.startswith("Unidentified"))

    ready = (kind == "Existing patient" and patient is not None) or kind != "Existing patient"
    if st.button("Add to queue", type="primary", key="wi_go", disabled=not (ready and allowed and doctors)):
        patient_id, name = None, None
        if kind == "Existing patient":
            patient_id, name = patient["patient_id"], patient["full_name"]
        else:
            if kind == "New patient":
                ok, patient_id = ui.act(rl.register_patient, **new_values)
                name = new_values["full_name"].strip()
            else:
                ok, patient_id = ui.act(rl.register_patient, "", unidentified=True)
                name = "Unidentified Patient"
            if ok:
                reset_fields("wi_new")
        if patient_id is not None:
            ok, token = ui.act(rl.walk_in, patient_id, doctor_id, uid, emergency, reason)
            if ok:
                st.session_state["ticket"] = {"token": token, "patient": name,
                                              "detail": doctor_label(doc_by_id[doctor_id]) + " · walk-in"}
                st.rerun()


# ==================================================================== book
with tab_book:
    st.subheader("Book an appointment")
    patient = patient_picker("bk")
    schedule_id, time_text = slot_picker("bk")
    if st.button("Book appointment", type="primary", key="bk_go", disabled=not (patient and schedule_id and time_text)):
        ok, _ = ui.act(rl.book_appointment, patient["patient_id"], schedule_id, time_text, uid)
        if ok:
            ui.flash(f'Booked {patient["full_name"]} at {time_text}.')
            st.rerun()


# ============================================================== appointments
with tab_appts:
    st.subheader("Today")
    ok, today_rows = ui.act(rl.get_todays_appointments)
    ui.html_table(today_rows or [], [
        ("Time", "appointment_time"), ("Patient", "patient_name"), ("Doctor", "doctor_name"),
        ("Type", lambda r: ui.esc(str(r["booking_type"]).title())),
        ("Status", lambda r: ui.pill(r["appointment_status"])), ("Token", "token_text"),
    ], "No appointments today", "Bookings and walk-ins for today will show here.")

    left, right = st.columns(2, gap="large")
    with left:
        st.subheader("Cancel an appointment")
        ok, cancellable = ui.act(rl.get_cancellable_appointments)
        cancellable = cancellable or []
        if not cancellable:
            st.caption("Nothing can be cancelled right now.")
        else:
            by_id = {a["appointment_id"]: a for a in cancellable}
            appt_id = st.selectbox("Appointment", list(by_id), key="cx_appt",
                                   format_func=lambda i, by_id=by_id: f'{ui.fmt_date(by_id[i]["appointment_date"])} {by_id[i]["appointment_time"]} · {by_id[i]["patient_name"]}')
            why = st.text_input("Reason", key="cx_why")
            if st.button("Cancel appointment", key="cx_go"):
                ok, _ = ui.act(rl.cancel_appointment, appt_id, why, uid)
                if ok:
                    ui.flash("Appointment cancelled and the patient was notified.")
                    st.rerun()

    with right:
        st.subheader("Doctor unavailable")
        ok, moved = ui.act(rl.get_appointments_needing_reassignment)
        moved = moved or []
        if not moved:
            st.caption("No booked appointments need a new doctor or time.")
        else:
            st.warning(f"{len(moved)} booked appointment(s) are on a day the doctor cannot attend.")
            by_id = {a["appointment_id"]: a for a in moved}
            appt_id = st.selectbox("Appointment to move", list(by_id), key="rs_appt",
                                   format_func=lambda i, by_id=by_id: f'{ui.fmt_date(by_id[i]["available_date"])} {by_id[i]["appointment_time"]} · {by_id[i]["patient_name"]}')
            new_schedule, new_time = slot_picker("rs")
            if st.button("Move appointment", key="rs_go", disabled=not (new_schedule and new_time)):
                ok, _ = ui.act(rl.reschedule_appointment, appt_id, new_schedule, new_time, uid)
                if ok:
                    ui.flash("Appointment moved and the patient was notified.")
                    st.rerun()


# ================================================================== patients
with tab_patients:
    st.subheader("Find a patient")
    text = st.text_input("Name or phone number", key="pt_q")
    if text.strip():
        ok, found = ui.act(rl.search_patients, text)
        ui.html_table(found or [], [("Name", "full_name"), ("Birth date", "date_of_birth"),
                                    ("Gender", lambda r: ui.esc(str(r["gender"]).title())), ("Phone", "phone")],
                      "No patient found", "Check the spelling, or register the patient below.")
    with st.expander("Register a new patient"):
        values, allowed = new_patient_fields("pt_new")
        if st.button("Save patient", type="primary", key="pt_go", disabled=not allowed):
            ok, _ = ui.act(rl.register_patient, **values)
            if ok:
                reset_fields("pt_new")
                ui.flash("Patient registered.")
                st.rerun()
