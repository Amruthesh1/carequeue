# ---------------------------------------------------------------
# admin_logic.py  -  everything the ADMIN can do.
# Records are never deleted: users and departments are switched off instead.
# ---------------------------------------------------------------
import re

from accounts import check_username, hash_password
from database import get_rows, run_command, run_transaction


# ---------------------------------------------------------------- staff
def get_users():
    return get_rows("SELECT user_id, username, full_name, role, is_active, created_at FROM users ORDER BY user_id")


def create_staff_user(username, password, full_name, role, admin_id):
    """For RECEPTIONIST or ADMIN. (Doctors: use create_doctor.)"""
    if role not in ("RECEPTIONIST", "ADMIN"):
        raise ValueError("Role must be RECEPTIONIST or ADMIN.")
    check_username(username)
    if full_name.strip() == "":
        raise ValueError("Full name is required.")
    return run_command("INSERT INTO users (username, password_hash, full_name, role) VALUES (%s, %s, %s, %s)",
                       (username, hash_password(password), full_name.strip(), role), admin_id)


def create_doctor(username, password, full_name, department_id, doctor_code,
                  specialization, minutes_per_patient, admin_id):
    """Creates the login AND the doctor record together (one transaction).
    LAST_INSERT_ID() = the id of the user row created one step before."""
    check_username(username)
    if not re.fullmatch("[A-Z0-9]{2,6}", doctor_code):
        raise ValueError("Doctor code: 2 to 6 capital letters or digits, e.g. CAR1.")
    if minutes_per_patient <= 0:
        raise ValueError("Minutes per patient must be more than 0.")
    steps = [
        ("INSERT INTO users (username, password_hash, full_name, role) VALUES (%s, %s, %s, 'DOCTOR')",
         (username, hash_password(password), full_name.strip())),
        ("INSERT INTO doctors (user_id, department_id, doctor_code, specialization, consultation_duration) "
         "VALUES (LAST_INSERT_ID(), %s, %s, %s, %s)",
         (department_id, doctor_code, specialization.strip() or None, minutes_per_patient)),
    ]
    new_ids = run_transaction(steps, admin_id)
    return new_ids[1]                                  # the doctor_id


def set_user_active(user_id, active, admin_id):
    if user_id == admin_id and not active:
        raise ValueError("You cannot switch off your own account.")
    run_command("UPDATE users SET is_active = %s WHERE user_id = %s", (active, user_id), admin_id)


def reset_password(user_id, new_password, admin_id):
    run_command("UPDATE users SET password_hash = %s WHERE user_id = %s",
                (hash_password(new_password), user_id), admin_id)


# ---------------------------------------------- departments and doctors
def get_departments():
    return get_rows("SELECT department_id, department_name, description, is_active FROM departments "
                    "ORDER BY department_name")


def add_department(name, description, admin_id):
    if name.strip() == "":
        raise ValueError("Department name is required.")
    return run_command("INSERT INTO departments (department_name, description) VALUES (%s, %s)",
                       (name.strip(), description.strip() or None), admin_id)


def get_doctors():
    return get_rows("""SELECT d.doctor_id, d.doctor_code, u.full_name AS doctor_name,
                              dep.department_name, d.specialization, d.consultation_duration, d.is_active
                         FROM doctors d
                         JOIN users u         ON u.user_id = d.user_id
                         JOIN departments dep ON dep.department_id = d.department_id
                        ORDER BY d.doctor_code""")


# ------------------------------------------------------------ schedules
def create_schedule(doctor_id, available_date, start, end, break_start, break_end, admin_id):
    """start/end/break are text like "09:00". break_start/break_end can be None."""
    if end <= start:
        raise ValueError("The end time must be after the start time.")
    if break_start is not None and not (start <= break_start < break_end <= end):
        raise ValueError("The break must be inside the working hours.")
    return run_command("""INSERT INTO doctor_schedules
                              (doctor_id, available_date, start_time, end_time, break_start, break_end)
                          VALUES (%s, %s, %s, %s, %s, %s)""",
                       (doctor_id, available_date, start, end, break_start, break_end), admin_id)


def get_schedules():
    return get_rows("""SELECT s.schedule_id, d.doctor_code, s.available_date, s.start_time, s.end_time,
                              s.break_start, s.break_end, s.availability_status
                         FROM doctor_schedules s JOIN doctors d ON d.doctor_id = s.doctor_id
                        WHERE s.available_date >= CURDATE()
                        ORDER BY s.available_date, d.doctor_code""")


def set_schedule_status(schedule_id, status, admin_id):
    run_command("UPDATE doctor_schedules SET availability_status = %s WHERE schedule_id = %s",
                (status, schedule_id), admin_id)


# -------------------------------------------------------- settings, reports
def get_settings():
    return get_rows("SELECT setting_key, setting_value, description FROM system_settings")


def update_setting(key, value, admin_id):
    if value.strip() == "":
        raise ValueError("The value cannot be empty.")
    run_command("UPDATE system_settings SET setting_value = %s WHERE setting_key = %s",
                (value.strip(), key), admin_id)


def get_daily_summary():
    return get_rows("SELECT * FROM v_daily_summary ORDER BY visit_date DESC")


def get_doctor_stats():
    return get_rows("SELECT * FROM v_doctor_stats ORDER BY doctor_code")


def get_waiting_times():
    return get_rows("SELECT * FROM v_waiting_times ORDER BY queue_date DESC, doctor_code")


def get_audit_log():
    return get_rows("""SELECT log_id, user_id, action, record_id, old_value, new_value, description, action_time
                         FROM audit_logs ORDER BY log_id DESC LIMIT 100""")
