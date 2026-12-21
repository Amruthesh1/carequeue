# ---------------------------------------------------------------
# scheduling.py  -  doctor schedules and free appointment times
#
# The database stores a doctor's WORKING HOURS (09:00 to 13:00, break 11:00-11:15,
# 15 minutes per patient). The list of bookable times (09:00, 09:15, ...)
# is worked out here. Times are simple text like "09:15".
# ---------------------------------------------------------------
from datetime import datetime, timedelta

from database import get_one, get_rows


def get_available_schedules(doctor_id=None):
    """Doctor working days that can be booked (today or later)."""
    if doctor_id is None:
        return get_rows("SELECT * FROM v_available_schedules ORDER BY available_date, doctor_name")
    return get_rows("SELECT * FROM v_available_schedules WHERE doctor_id = %s "
                    "ORDER BY available_date", (doctor_id,))


def make_all_slots(start, end, minutes, break_start=None, break_end=None):
    """All possible times of one working day, e.g. ["09:00", "09:15", ...].
    Every argument time is text like "09:00"."""
    slots = []
    current = datetime.strptime(start, "%H:%M")
    stop = datetime.strptime(end, "%H:%M")
    step = timedelta(minutes=minutes)

    while current + step <= stop:                       # the slot must finish before closing time
        slot_end = current + step
        inside_break = False
        if break_start is not None:
            b_start = datetime.strptime(break_start, "%H:%M")
            b_end = datetime.strptime(break_end, "%H:%M")
            if current < b_end and slot_end > b_start:  # overlaps the break
                inside_break = True
        if not inside_break:
            slots.append(current.strftime("%H:%M"))
        current = current + step
    return slots


def get_free_slots(schedule_id):
    """The times a patient can still book for one schedule."""
    schedule = get_one("SELECT * FROM v_available_schedules WHERE schedule_id = %s", (schedule_id,))
    if schedule is None:
        raise ValueError("That schedule is not available.")

    all_slots = make_all_slots(schedule["start_time"], schedule["end_time"],
                               schedule["consultation_duration"],
                               schedule["break_start"], schedule["break_end"])

    booked_rows = get_rows("SELECT appointment_time FROM v_booked_slots WHERE schedule_id = %s", (schedule_id,))
    booked = [row["appointment_time"] for row in booked_rows]

    free = [slot for slot in all_slots if slot not in booked]

    # for TODAY, remove the times that are already over
    now = get_one("SELECT CURDATE() AS today, CURTIME() AS now_time")
    if schedule["available_date"] == now["today"]:
        free = [slot for slot in free if slot > now["now_time"]]
    return free
