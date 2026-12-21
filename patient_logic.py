# ---------------------------------------------------------------
# patient_logic.py  -  everything a PATIENT can do.
#
# patient_id always comes from the logged-in user, so a patient can
# only see and change THEIR OWN data.
# ---------------------------------------------------------------
from database import call_procedure, get_rows


def book_appointment(patient_id, schedule_id, time_text):
    """The database procedure checks every rule and sends the 'booked' notification."""
    call_procedure("CALL sp_book_appointment(%s,%s,%s,@appointment_id)",
                   (patient_id, schedule_id, time_text), ["@appointment_id"])


def get_my_appointments(patient_id):
    return get_rows("""SELECT appointment_id, doctor_name, department_name, appointment_date,
                              appointment_time, booking_type, appointment_status, token_text, cancel_reason
                         FROM v_appointment_details
                        WHERE patient_id = %s
                        ORDER BY appointment_date DESC, appointment_time DESC""", (patient_id,))


def cancel_my_appointment(patient_id, appointment_id, reason):
    """The procedure checks that the appointment really belongs to this patient."""
    if reason.strip() == "":
        raise ValueError("Please type the reason.")
    call_procedure("CALL sp_cancel_my_appointment(%s,%s,%s)",
                   (patient_id, appointment_id, reason.strip()), ["1"])


def get_my_queue_status(patient_id):
    """My token and place in today's queue."""
    return get_rows("""SELECT token_text, doctor_name, department_name, token_status,
                              queue_position, est_wait_minutes
                         FROM v_todays_queue
                        WHERE patient_id = %s
                          AND token_status IN ('WAITING','CALLED','IN_PROGRESS','SKIPPED')""", (patient_id,))


def get_my_notifications(patient_id):
    return get_rows("""SELECT message, notification_type, created_at
                         FROM notifications WHERE patient_id = %s
                        ORDER BY created_at DESC, notification_id DESC""", (patient_id,))
