# ---------------------------------------------------------------
# reception_logic.py  -  everything the RECEPTIONIST can do.
#
# Each function = one action. It uses the 4 helpers from database.py:
#   get_rows / get_one   -> read data
#   run_command          -> one INSERT / UPDATE
#   run_transaction      -> several changes together
#   call_procedure       -> use a ready-made procedure of the database
# The database itself (triggers, constraints) also checks the rules,
# so a wrong action raises an error with a clear message.
# ---------------------------------------------------------------
from database import call_procedure, get_one, get_rows, run_command, run_transaction
from scheduling import get_free_slots


# ------------------------------------------------------------- patients
def search_patients(text):
    if text.strip() == "":
        raise ValueError("Type a name or phone number to search.")
    like = "%" + text.strip() + "%"
    return get_rows("""SELECT patient_id, full_name, date_of_birth, gender, phone
                         FROM patients
                        WHERE full_name LIKE %s OR phone LIKE %s
                        ORDER BY full_name LIMIT 20""", (like, like))


def find_similar_patients(full_name, date_of_birth, phone):
    """Same name AND (same birth date OR same phone) -> maybe the same person."""
    return get_rows("""SELECT patient_id, full_name, date_of_birth, phone
                         FROM patients
                        WHERE is_unidentified = FALSE AND full_name = %s
                          AND (date_of_birth <=> %s OR (%s IS NOT NULL AND phone = %s))""",
                    (full_name.strip(), date_of_birth, phone or None, phone or None))


def register_patient(full_name, date_of_birth=None, gender="UNKNOWN", phone="",
                     email="", address="", unidentified=False):
    """Create a patient (no login). Returns the new patient_id."""
    if unidentified and full_name.strip() == "":
        full_name = "Unidentified Patient"
    if full_name.strip() == "":
        raise ValueError("Full name is required.")
    phone = phone.replace(" ", "").replace("-", "")
    if phone != "" and not (phone.lstrip("+").isdigit() and 7 <= len(phone) <= 15):
        raise ValueError("Phone number must have 7 to 15 digits.")

    return run_command("""INSERT INTO patients
                              (full_name, date_of_birth, gender, phone, email, address, is_unidentified)
                          VALUES (%s, %s, %s, %s, %s, %s, %s)""",
                       (full_name.strip(), date_of_birth, gender, phone or None,
                        email.strip() or None, address.strip() or None, unidentified))


# --------------------------------------------------------- appointments
def book_appointment(patient_id, schedule_id, time_text, user_id):
    """Book a time for a patient. The database procedure checks all the rules
    (doctor available, inside working hours, not in the break, slot free...)."""
    call_procedure("CALL sp_book_appointment(%s,%s,%s,@appointment_id)",
                   (patient_id, schedule_id, time_text), ["@appointment_id"], user_id)


def get_booked_today():
    """Online appointments of today that have not checked in yet."""
    return get_rows("""SELECT * FROM v_appointment_details
                        WHERE appointment_date = CURDATE() AND appointment_status = 'BOOKED'
                          AND booking_type = 'ONLINE'
                        ORDER BY doctor_name, appointment_time""")


def get_todays_appointments():
    return get_rows("""SELECT * FROM v_appointment_details
                        WHERE appointment_date = CURDATE()
                        ORDER BY doctor_name, appointment_time""")


def get_cancellable_appointments():
    return get_rows("""SELECT * FROM v_appointment_details
                        WHERE (appointment_status = 'BOOKED' AND appointment_date >= CURDATE())
                           OR (appointment_status = 'CHECKED_IN' AND appointment_date = CURDATE())
                        ORDER BY appointment_date, appointment_time""")


def cancel_appointment(appointment_id, reason, user_id):
    if reason.strip() == "":
        raise ValueError("Please type the cancellation reason.")
    appt = get_one("""SELECT a.patient_id, a.appointment_status, t.token_id, t.token_status
                        FROM appointments a
                        LEFT JOIN queue_tokens t ON t.appointment_id = a.appointment_id
                       WHERE a.appointment_id = %s""", (appointment_id,))
    if appt is None:
        raise ValueError("Appointment not found.")

    message = ("INSERT INTO notifications (patient_id, appointment_id, message, notification_type) "
               "VALUES (%s, %s, 'Your appointment has been cancelled by the hospital.', 'CANCELLED')",
               (appt["patient_id"], appointment_id))

    if appt["appointment_status"] == "BOOKED":
        steps = [("UPDATE appointments SET appointment_status = 'CANCELLED', cancelled_at = NOW(), "
                  "cancel_reason = %s WHERE appointment_id = %s", (reason.strip(), appointment_id)),
                 message]
    elif appt["appointment_status"] == "CHECKED_IN" and appt["token_status"] in ("WAITING", "SKIPPED"):
        # cancelling the TOKEN makes the database cancel the appointment too
        steps = [("UPDATE queue_tokens SET token_status = 'CANCELLED' WHERE token_id = %s", (appt["token_id"],)),
                 ("UPDATE appointments SET cancel_reason = %s WHERE appointment_id = %s",
                  (reason.strip(), appointment_id)),
                 message]
    elif appt["appointment_status"] == "CHECKED_IN":
        raise ValueError("The patient is already with the doctor, so it cannot be cancelled.")
    else:
        raise ValueError("A " + appt["appointment_status"] + " appointment cannot be cancelled.")
    run_transaction(steps, user_id)


def get_appointments_needing_reassignment():
    """Booked appointments whose doctor is on leave / unavailable."""
    return get_rows("""SELECT a.appointment_id, a.patient_id, p.full_name AS patient_name,
                              s.available_date, a.appointment_time, s.availability_status
                         FROM appointments a
                         JOIN doctor_schedules s ON s.schedule_id = a.schedule_id
                         JOIN patients p         ON p.patient_id  = a.patient_id
                        WHERE a.appointment_status = 'BOOKED'
                          AND s.availability_status <> 'AVAILABLE'
                          AND s.available_date >= CURDATE()
                        ORDER BY s.available_date, a.appointment_time""")


def reschedule_appointment(appointment_id, new_schedule_id, new_time, user_id):
    appt = get_one("SELECT patient_id, appointment_status FROM appointments WHERE appointment_id = %s",
                   (appointment_id,))
    if appt is None:
        raise ValueError("Appointment not found.")
    if appt["appointment_status"] != "BOOKED":
        raise ValueError("Only BOOKED appointments can be moved.")
    if new_time not in get_free_slots(new_schedule_id):
        raise ValueError("That time is not free for the chosen doctor and date.")
    steps = [("UPDATE appointments SET schedule_id = %s, appointment_time = %s WHERE appointment_id = %s",
              (new_schedule_id, new_time, appointment_id)),
             ("INSERT INTO notifications (patient_id, appointment_id, message, notification_type) "
              "VALUES (%s, %s, %s, 'RESCHEDULED')",
              (appt["patient_id"], appointment_id, "Your appointment was moved to " + new_time + "."))]
    run_transaction(steps, user_id)


# ------------------------------------------- check-in, walk-in, emergency
def make_priority(emergency, reason):
    """Emergency patients need a reason. Returns (priority, reason)."""
    if emergency:
        if reason.strip() == "":
            raise ValueError("Please type the emergency reason.")
        return 1, reason.strip()
    return 0, None


def check_in(appointment_id, user_id, emergency=False, reason=""):
    """Returns the token text, e.g. "CAR1-005"."""
    priority, reason = make_priority(emergency, reason)
    token_id, token_text = call_procedure(
        "CALL sp_check_in(%s,%s,%s,%s,@token_id,@token_text)",
        (appointment_id, user_id, priority, reason), ["@token_id", "@token_text"], user_id)
    return token_text


def walk_in(patient_id, doctor_id, user_id, emergency=False, reason=""):
    """A patient without appointment. Returns the token text."""
    priority, reason = make_priority(emergency, reason)
    appointment_id, token_id, token_text = call_procedure(
        "CALL sp_register_walk_in(%s,%s,%s,%s,%s,@appointment_id,@token_id,@token_text)",
        (patient_id, doctor_id, user_id, priority, reason),
        ["@appointment_id", "@token_id", "@token_text"], user_id)
    return token_text


def make_emergency(token_id, reason, user_id):
    if reason.strip() == "":
        raise ValueError("Please type the emergency reason.")
    run_command("UPDATE queue_tokens SET priority = 1, priority_reason = %s WHERE token_id = %s",
                (reason.strip(), token_id), user_id)


def cancel_token(token_id, user_id):
    token = get_one("SELECT token_status FROM queue_tokens WHERE token_id = %s", (token_id,))
    if token is None:
        raise ValueError("Token not found.")
    if token["token_status"] not in ("WAITING", "SKIPPED"):
        raise ValueError("Only WAITING or SKIPPED patients can be cancelled.")
    run_command("UPDATE queue_tokens SET token_status = 'CANCELLED' WHERE token_id = %s", (token_id,), user_id)


# --------------------------------------------------------------- queues
def get_todays_queue(doctor_id=None):
    sql = "SELECT * FROM v_todays_queue"
    values = ()
    if doctor_id is not None:
        sql = sql + " WHERE doctor_id = %s"
        values = (doctor_id,)
    # patient with the doctor first, then waiting in order, then the rest
    sql = sql + """ ORDER BY doctor_code,
                    CASE token_status WHEN 'IN_PROGRESS' THEN 0 WHEN 'CALLED' THEN 1
                         WHEN 'WAITING' THEN 2 WHEN 'SKIPPED' THEN 3 ELSE 4 END,
                    queue_position, token_id"""
    return get_rows(sql, values)


def change_queue_status(queue_id, from_status, to_status, user_id):
    queue = get_one("SELECT status FROM queues WHERE queue_id = %s", (queue_id,))
    if queue is None or queue["status"] != from_status:
        raise ValueError("The queue is not " + from_status + ".")
    run_command("UPDATE queues SET status = %s WHERE queue_id = %s", (to_status, queue_id), user_id)


def pause_queue(queue_id, user_id):
    change_queue_status(queue_id, "OPEN", "PAUSED", user_id)


def reopen_queue(queue_id, user_id):
    change_queue_status(queue_id, "PAUSED", "OPEN", user_id)


def close_queue(queue_id, user_id):
    """End of day: waiting patients expire, called/skipped become no-show,
    booked patients who never came become no-show. All in ONE transaction."""
    queue = get_one("SELECT doctor_id, queue_date, status FROM queues WHERE queue_id = %s", (queue_id,))
    if queue is None:
        raise ValueError("Queue not found.")
    if queue["status"] == "CLOSED":
        raise ValueError("This queue is already closed.")
    busy = get_one("SELECT COUNT(*) AS n FROM queue_tokens WHERE queue_id = %s AND token_status = 'IN_PROGRESS'",
                   (queue_id,))
    if busy["n"] > 0:
        raise ValueError("Cannot close the queue while a consultation is in progress.")

    steps = [
        ("UPDATE queue_tokens SET token_status = 'EXPIRED' WHERE queue_id = %s AND token_status = 'WAITING'",
         (queue_id,)),
        ("UPDATE queue_tokens SET token_status = 'NO_SHOW' WHERE queue_id = %s "
         "AND token_status IN ('CALLED','SKIPPED')", (queue_id,)),
        ("UPDATE appointments a JOIN doctor_schedules s ON s.schedule_id = a.schedule_id "
         "SET a.appointment_status = 'NO_SHOW' "
         "WHERE s.doctor_id = %s AND s.available_date = %s AND a.appointment_status = 'BOOKED'",
         (queue["doctor_id"], queue["queue_date"])),
        ("UPDATE queues SET status = 'CLOSED' WHERE queue_id = %s", (queue_id,)),
    ]
    run_transaction(steps, user_id)
