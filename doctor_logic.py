# ---------------------------------------------------------------
# doctor_logic.py  -  everything the DOCTOR can do.
#
# Important rule: a doctor may only touch patients in THEIR OWN queue.
# doctor_id always comes from the logged-in user, never from the screen.
# ---------------------------------------------------------------
from database import get_one, get_rows, run_command, run_transaction


def get_my_queue(doctor_id):
    return get_rows("""SELECT queue_id, token_id, token_text, patient_name, priority, priority_reason,
                              token_status, check_in_time, queue_position, est_wait_minutes, queue_status
                         FROM v_todays_queue
                        WHERE doctor_id = %s
                        ORDER BY CASE token_status WHEN 'IN_PROGRESS' THEN 0 WHEN 'CALLED' THEN 1
                                 WHEN 'WAITING' THEN 2 WHEN 'SKIPPED' THEN 3 ELSE 4 END,
                                 queue_position, token_id""", (doctor_id,))


def check_my_token(token_id, doctor_id):
    """Make sure this token belongs to this doctor's queue. Returns its status."""
    token = get_one("""SELECT t.token_status, q.doctor_id
                         FROM queue_tokens t JOIN queues q ON q.queue_id = t.queue_id
                        WHERE t.token_id = %s""", (token_id,))
    if token is None:
        raise ValueError("Token not found.")
    if token["doctor_id"] != doctor_id:
        raise ValueError("That patient is not in your queue.")
    return token["token_status"]


def call_next_patient(doctor_id, user_id):
    """Calls the first waiting patient (emergencies first). Returns the patient, or None."""
    nxt = get_one("""SELECT token_id, token_text, patient_name FROM v_todays_queue
                      WHERE doctor_id = %s AND queue_position = 1""", (doctor_id,))
    if nxt is None:
        return None
    run_command("UPDATE queue_tokens SET token_status = 'CALLED' WHERE token_id = %s",
                (nxt["token_id"],), user_id)
    return nxt


def change_status(token_id, doctor_id, allowed_from, new_status, user_id, error_text):
    status = check_my_token(token_id, doctor_id)
    if status not in allowed_from:
        raise ValueError(error_text)
    run_command("UPDATE queue_tokens SET token_status = %s WHERE token_id = %s",
                (new_status, token_id), user_id)


def skip_patient(token_id, doctor_id, user_id):
    change_status(token_id, doctor_id, ["CALLED"], "SKIPPED", user_id, "Only a CALLED patient can be skipped.")


def recall_patient(token_id, doctor_id, user_id):
    change_status(token_id, doctor_id, ["SKIPPED"], "CALLED", user_id, "Only a SKIPPED patient can be recalled.")


def mark_no_show(token_id, doctor_id, user_id):
    change_status(token_id, doctor_id, ["CALLED", "SKIPPED"], "NO_SHOW", user_id,
                  "Only a CALLED or SKIPPED patient can be marked NO_SHOW.")


def make_emergency(token_id, doctor_id, reason, user_id):
    check_my_token(token_id, doctor_id)
    if reason.strip() == "":
        raise ValueError("Please type the emergency reason.")
    run_command("UPDATE queue_tokens SET priority = 1, priority_reason = %s WHERE token_id = %s",
                (reason.strip(), token_id), user_id)


def start_consultation(token_id, doctor_id, user_id):
    """CALLED -> IN_PROGRESS and create the consultation record (together)."""
    if check_my_token(token_id, doctor_id) != "CALLED":
        raise ValueError("Call the patient first (the status must be CALLED).")
    run_transaction([
        ("UPDATE queue_tokens SET token_status = 'IN_PROGRESS' WHERE token_id = %s", (token_id,)),
        ("INSERT INTO consultations (token_id, start_time) VALUES (%s, NOW())", (token_id,)),
    ], user_id)


def finish_consultation(token_id, doctor_id, notes, user_id):
    """Save the notes and mark the patient COMPLETED (together)."""
    if check_my_token(token_id, doctor_id) != "IN_PROGRESS":
        raise ValueError("There is no consultation in progress for this patient.")
    run_transaction([
        ("UPDATE consultations SET end_time = NOW(), consultation_notes = %s "
         "WHERE token_id = %s AND end_time IS NULL", (notes.strip() or None, token_id)),
        ("UPDATE queue_tokens SET token_status = 'COMPLETED' WHERE token_id = %s", (token_id,)),
    ], user_id)


def get_my_consultations(doctor_id):
    return get_rows("""SELECT q.queue_date, c.start_time, c.end_time, c.consultation_notes
                         FROM consultations c
                         JOIN queue_tokens t ON t.token_id = c.token_id
                         JOIN queues q       ON q.queue_id = t.queue_id
                        WHERE q.doctor_id = %s
                        ORDER BY c.start_time DESC LIMIT 50""", (doctor_id,))


def change_my_queue_status(doctor_id, queue_id, from_status, to_status, user_id):
    queue = get_one("SELECT doctor_id, status FROM queues WHERE queue_id = %s", (queue_id,))
    if queue is None or queue["doctor_id"] != doctor_id:
        raise ValueError("That is not your queue.")
    if queue["status"] != from_status:
        raise ValueError("Your queue is not " + from_status + ".")
    run_command("UPDATE queues SET status = %s WHERE queue_id = %s", (to_status, queue_id), user_id)


def get_my_schedules(doctor_id):
    return get_rows("""SELECT schedule_id, available_date, start_time, end_time, availability_status
                         FROM doctor_schedules
                        WHERE doctor_id = %s AND available_date >= CURDATE()
                        ORDER BY available_date""", (doctor_id,))


def set_my_availability(doctor_id, schedule_id, status, user_id):
    schedule = get_one("SELECT doctor_id FROM doctor_schedules WHERE schedule_id = %s", (schedule_id,))
    if schedule is None or schedule["doctor_id"] != doctor_id:
        raise ValueError("That is not your schedule.")
    run_command("UPDATE doctor_schedules SET availability_status = %s WHERE schedule_id = %s",
                (status, schedule_id), user_id)
