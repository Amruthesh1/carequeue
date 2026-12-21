# CareQueue – Hospital Queue Management (Python + MySQL + Streamlit)
Handover summary. Paste this file into a new chat to continue the project.

## 1. Project
College project: Hospital Patient Queue Management System.
- Database: MySQL, `hospital_queue_db` (created by `hospital_queue_db.sql`, with tables, views,
  triggers, stored procedures, sample data). Design document: `sqldocumentation.docx`.
- Backend: plain Python modules (no classes) around `mysql.connector`.
- Front end: Streamlit, multi-role (PATIENT, DOCTOR, RECEPTIONIST, ADMIN). App name "CareQueue"
  (`APP_NAME` in `ui.py`).

## 2. Folder (all backend files stay in the project ROOT because they import each other by plain name)
```
project/
├── app.py                  sign-in / create patient account, then role-based navigation (st.navigation)
├── ui.py                   theme CSS + helpers (pill, html_table, stat_row, ticket, act, flash, require_role)
├── views/
│   ├── reception.py        DONE  (6 tabs)
│   ├── doctor.py           DONE  (3 tabs)
│   ├── patient.py          DONE  (4 tabs)
│   └── admin.py            DONE  (6 tabs)
├── config.py               reads .streamlit/secrets.toml ([mysql] host/user/password/database), needs Python 3.11+
├── database.py             get_rows / get_one / run_command / run_transaction / call_procedure / error_message
├── accounts.py             login, bcrypt hashing, register_patient_account
├── scheduling.py           get_available_schedules, make_all_slots, get_free_slots
├── patient_logic.py  doctor_logic.py  reception_logic.py  admin_logic.py
├── set_passwords.py        run ONCE: gives sample users a real bcrypt hash (demo password Demo@1234)
├── requirements.txt        streamlit>=1.40, mysql-connector-python, bcrypt
├── .gitignore              ignores .streamlit/secrets.toml
├── .streamlit/config.toml  light theme (teal #0E7C7B, ink #12303A)
├── .streamlit/secrets.toml (you create it from secrets.toml.example; never upload it)
├── db/hospital_queue_db.sql   docs/sqldocumentation.docx   (optional tidy-up)
```

## 3. How to run
1. Run `hospital_queue_db.sql` in MySQL.
2. Copy `.streamlit/secrets.toml.example` to `.streamlit/secrets.toml`, enter the MySQL password.
3. `pip install -r requirements.txt`
4. `python set_passwords.py`   (once)
5. `streamlit run app.py`
Sample logins (password `Demo@1234`): admin, reception1, reception2, dr_menon, dr_pillai, dr_kumar,
dr_joseph, dr_nair. Patients register themselves on the sign-in screen.

## 4. What is built
**Sign-in screen (app.py):** brand panel, Sign in, Create patient account (calls `sp_register_patient_account`).
After login the sidebar shows only that role's pages. Admin sees Administration + Reception.

**Reception desk (views/reception.py)** uses `reception_logic` + `scheduling`:
Live queue (stats, one card per doctor, token table, mark emergency / cancel token, pause/reopen/close queue),
Check-in (booked online patients -> token ticket, optional emergency), Walk-in (existing / new with duplicate
warning / unidentified), Book (patient search, doctor -> date -> free time), Appointments (today list, cancel,
move appointments when the doctor is unavailable), Patients (search, register).

**Doctor desk (views/doctor.py)** uses `doctor_logic`; doctor_id comes from the logged-in user:
Today's queue (stats, current-patient panel: Call next / Start / Skip / No-show / notes + Finish, table,
recall skipped, mark emergency, pause/reopen own queue), Past consultations (last 50), My schedule (change
availability: Available / Unavailable / On leave).

## 5. Conventions used in the code
- Pages never contain SQL. They call logic functions; the logic functions call `database.py` helpers.
- Every action goes through `ui.act(function, *args)`: errors become friendly messages via `database.error_message`.
  After a successful change: `ui.flash("message")` then `st.rerun()`; `ui.show_flash()` at the top of the page.
- Page guard at the top of each page: `user = ui.require_role("DOCTOR")`.
- Dropdown label lambdas bind their dictionary as a default argument (`lambda i, by_id=by_id: ...`).
- User text shown in HTML always goes through `ui.esc()`.
- Views used: v_todays_queue, v_appointment_details, v_available_schedules, v_booked_slots, v_doctor_list,
  v_daily_summary, v_doctor_stats, v_waiting_times.

**Patient page (views/patient.py)** uses `patient_logic`; patient_id comes from the login:
Today (token ticket with place in line and estimated wait, refreshes itself every 15 seconds, reminder of today's booking),
Book (doctor -> date -> free time), My appointments (upcoming, cancel with reason, history), Notifications.

**Admin page (views/admin.py)** uses `admin_logic`:
Overview (today's numbers, charts: visits by day, average wait per doctor, doctor workload), Users (add reception/admin staff,
switch accounts on/off, reset password), Doctors & departments (add doctor with login, add department), Schedules (add working
day with optional break, change day status), Settings (edit system_settings), Audit log (last 100 changes).

`ui.slot_picker` (doctor -> date -> time) is shared by the Reception and Patient pages. The Reception walk-in list only shows
doctors with an AVAILABLE schedule today.

## 6. Still to build
Nothing required. Remaining polish: README with screenshots, optional tidy-up (SQL into db/, docs into docs/),
decide local demo vs hosted MySQL deployment, and a full end-to-end test against the real database.

## 7. Known notes
- Not yet tested against the real MySQL data. Test the whole flow: book -> check-in -> call -> start -> finish -> close queue.
- Walk-in with a NEW patient registers the patient first, then adds the token. If the second step fails the
  patient record already exists (the duplicate warning will show on a retry).
- A new MySQL connection is opened per query (fine for a demo; can be pooled later).
- Streamlit Community Cloud cannot reach a MySQL on `localhost`; use a hosted MySQL and put its details in the
  app's Secrets box. For a college demo `streamlit run app.py` locally is enough.
- `root` is used as the DB user (fine for a college project; the SQL file's PART 5B describes a limited account).

## 8. Prompt to continue in a new chat
"I am building a Python + MySQL + Streamlit hospital queue app (CareQueue). Here is HANDOVER.md and my project
files. All four role screens are built. Please help me with: <your question, e.g. fix an error, add a feature, write the README>."
