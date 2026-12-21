/* =====================================================================
   HOSPITAL PATIENT QUEUE MANAGEMENT SYSTEM
   Database implementation + test script  (MySQL 8.0.16 or later)
   =====================================================================

   WHAT THIS FILE DOES
   -------------------
   It builds the database exactly as described in the design document
   and then tests it. Run the WHOLE file from top to bottom.

   HOW TO RUN
   ----------
   * Command line :  mysql -u root -p < hospital_queue_db.sql
   * MySQL Workbench: File > Open SQL Script, then click the lightning
     bolt (Execute All). Do NOT run it line by line the first time.
   * Running it again is safe: Part 0 deletes the old database and
     rebuilds everything from scratch.

   HOW THE FILE IS ORGANISED
   -------------------------
   Part 0  Set up the database
   Part 1  Tables (12)                   <- the "physical design"
   Part 2  Indexes (speed up searches)
   Part 3  Views (saved SELECT queries for the app and reports)
   Part 4  Triggers (rules the database enforces automatically)
   Part 5  Stored procedures (multi-step operations in ONE transaction)
   Part 5B Security: authentication + authorization (accounts, roles, GRANTs)
   Part 6  Sample data
   Part 7  Tests  (expected result: every line says PASS)
   Part 8  Try-it-yourself queries

   SMALL ADDITIONS TO THE DESIGN DOCUMENT (all marked "ADDED")
   -----------------------------------------------------------
   1. CHECK on appointments: WALK_IN has no time, ONLINE must have one.
   2. trg_appointment_validate: Section 4.6 lists allowed appointment
      status changes, so a trigger enforces them like the token ones.
   3. trg_token_validate also enforces two business rules from 1.8:
      "only one CALLED/IN_PROGRESS token per doctor" and
      "calling is blocked unless the queue is OPEN".
   4. sp_issue_token (helper) and sp_register_walk_in: FR-06 needs the
      walk-in appointment and its token created in ONE transaction.
   5. Part 5B (security) and the views/procedures it needs: see the
      explanation at the top of Part 5B.
   ===================================================================== */


/* =====================================================================
   PART 0 - SET UP THE DATABASE
   ===================================================================== */

DROP DATABASE IF EXISTS hospital_queue_db;

-- utf8mb4 = can store any language/emoji (design doc 4.1)
CREATE DATABASE hospital_queue_db CHARACTER SET utf8mb4;
USE hospital_queue_db;
SET SQL_SAFE_UPDATES = 0;
-- Time zone is set ONCE for this session (design doc 1.7). India = +05:30.
SET time_zone = '+05:30';

-- Strict mode: bad data (e.g. an invalid ENUM value) gives an ERROR
-- instead of being silently changed. This is MySQL 8's default.
SET SESSION sql_mode = 'ONLY_FULL_GROUP_BY,STRICT_TRANS_TABLES,NO_ZERO_IN_DATE,NO_ZERO_DATE,ERROR_FOR_DIVISION_BY_ZERO,NO_ENGINE_SUBSTITUTION';


/* =====================================================================
   PART 1 - TABLES
   Quick vocabulary:
     PRIMARY KEY  = the column that uniquely identifies each row
     FOREIGN KEY  = a column that points to a row in another table
     UNIQUE       = no two rows may have the same value
     CHECK        = a rule every row must satisfy
     ENUM         = a column that only accepts values from a fixed list
     ON DELETE RESTRICT = you cannot delete a parent row while child
                          rows still point to it
   Tables are created PARENTS FIRST, because a foreign key can only
   point to a table that already exists.
   ===================================================================== */

-- ---------------------------------------------------------------------
-- 1.1 USERS: anyone who can log in (admin, doctor, receptionist, patient)
-- ---------------------------------------------------------------------
CREATE TABLE users (
    user_id        INT           AUTO_INCREMENT PRIMARY KEY,
    username       VARCHAR(50)   NOT NULL,
    password_hash  VARCHAR(255)  NOT NULL,      -- bcrypt/Argon2 hash, NEVER the real password
    full_name      VARCHAR(100)  NOT NULL,
    role           ENUM('ADMIN','DOCTOR','RECEPTIONIST','PATIENT') NOT NULL,
    is_active      BOOLEAN       DEFAULT TRUE,
    created_at     DATETIME      DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT uq_users_username UNIQUE (username)
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 1.2 PATIENTS: the patient's profile. user_id is NULL for patients
--     who have no login (e.g. walk-ins registered by reception).
-- ---------------------------------------------------------------------
CREATE TABLE patients (
    patient_id       INT           AUTO_INCREMENT PRIMARY KEY,
    user_id          INT           NULL,
    full_name        VARCHAR(100)  NOT NULL,
    date_of_birth    DATE          NULL,
    gender           ENUM('MALE','FEMALE','OTHER','UNKNOWN') DEFAULT 'UNKNOWN',
    phone            VARCHAR(15)   NULL,        -- indexed but NOT unique (family members share phones)
    email            VARCHAR(100)  NULL,
    address          TEXT          NULL,
    is_unidentified  BOOLEAN       DEFAULT FALSE,
    created_at       DATETIME      DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT uq_patients_user  UNIQUE (user_id),            -- 1 user : 0..1 patient profile
    CONSTRAINT fk_patients_user  FOREIGN KEY (user_id)
        REFERENCES users (user_id) ON DELETE RESTRICT
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 1.3 DEPARTMENTS
-- ---------------------------------------------------------------------
CREATE TABLE departments (
    department_id    INT           AUTO_INCREMENT PRIMARY KEY,
    department_name  VARCHAR(100)  NOT NULL,
    description      TEXT          NULL,
    is_active        BOOLEAN       DEFAULT TRUE,   -- departments are deactivated, never deleted
    CONSTRAINT uq_department_name UNIQUE (department_name)
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 1.4 DOCTORS: the doctor's NAME lives in USERS (no repeated data).
--     doctor_code (e.g. CAR1) is the prefix used in token text CAR1-007.
-- ---------------------------------------------------------------------
CREATE TABLE doctors (
    doctor_id              INT           AUTO_INCREMENT PRIMARY KEY,
    user_id                INT           NOT NULL,
    department_id          INT           NOT NULL,
    doctor_code            VARCHAR(6)    NOT NULL,
    specialization         VARCHAR(100)  NULL,
    consultation_duration  INT           NOT NULL DEFAULT 10,   -- minutes per patient
    is_active              BOOLEAN       DEFAULT TRUE,
    CONSTRAINT uq_doctors_user   UNIQUE (user_id),
    CONSTRAINT uq_doctors_code   UNIQUE (doctor_code),
    CONSTRAINT chk_doctor_duration CHECK (consultation_duration > 0),
    CONSTRAINT fk_doctors_user   FOREIGN KEY (user_id)
        REFERENCES users (user_id) ON DELETE RESTRICT,
    CONSTRAINT fk_doctors_dept   FOREIGN KEY (department_id)
        REFERENCES departments (department_id) ON DELETE RESTRICT
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 1.5 DOCTOR_SCHEDULES: one row = one doctor's working day.
--     Appointment slots are generated from start/end time, the optional
--     break and the doctor's consultation_duration (done in Python).
-- ---------------------------------------------------------------------
CREATE TABLE doctor_schedules (
    schedule_id          INT   AUTO_INCREMENT PRIMARY KEY,
    doctor_id            INT   NOT NULL,
    available_date       DATE  NOT NULL,
    start_time           TIME  NOT NULL,
    end_time             TIME  NOT NULL,
    break_start          TIME  NULL,
    break_end            TIME  NULL,
    availability_status  ENUM('AVAILABLE','UNAVAILABLE','ON_LEAVE') DEFAULT 'AVAILABLE',
    CONSTRAINT uq_schedule_doctor_date UNIQUE (doctor_id, available_date),   -- 1 schedule per doctor per day
    CONSTRAINT chk_sched_hours       CHECK (end_time > start_time),
    -- a break needs BOTH a start and an end (or neither):
    CONSTRAINT chk_sched_break_pair  CHECK ((break_start IS NULL AND break_end IS NULL)
                                         OR (break_start IS NOT NULL AND break_end IS NOT NULL)),
    CONSTRAINT chk_sched_break_order CHECK (break_end > break_start),
    CONSTRAINT fk_schedule_doctor FOREIGN KEY (doctor_id)
        REFERENCES doctors (doctor_id) ON DELETE RESTRICT
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 1.6 APPOINTMENTS: online bookings AND walk-ins share this one table.
--     The doctor and date are NOT stored here; they come from the
--     schedule (this keeps the design in 3NF).
--
--     active_slot is a "generated column": MySQL fills it automatically.
--     It equals appointment_time, EXCEPT it becomes NULL when the
--     booking is CANCELLED. Because (schedule_id, active_slot) is UNIQUE,
--     two active bookings cannot take the same time slot, but a
--     cancelled booking frees its slot. (UNIQUE allows many NULLs, so
--     walk-ins, which have no time, never block anything.)
-- ---------------------------------------------------------------------
CREATE TABLE appointments (
    appointment_id      INT           AUTO_INCREMENT PRIMARY KEY,
    patient_id          INT           NOT NULL,
    schedule_id         INT           NOT NULL,
    appointment_time    TIME          NULL,                 -- NULL for walk-ins
    booking_type        ENUM('ONLINE','WALK_IN') NOT NULL,
    appointment_status  ENUM('BOOKED','CHECKED_IN','COMPLETED','CANCELLED','NO_SHOW','NOT_SEEN')
                        DEFAULT 'BOOKED',
    cancelled_at        DATETIME      NULL,
    cancel_reason       VARCHAR(255)  NULL,                 -- the Python service requires a reason
    created_at          DATETIME      DEFAULT CURRENT_TIMESTAMP,
    active_slot         TIME GENERATED ALWAYS AS
        (CASE WHEN appointment_status = 'CANCELLED' THEN NULL ELSE appointment_time END) STORED,
    CONSTRAINT uq_schedule_slot UNIQUE (schedule_id, active_slot),
    -- ADDED: walk-in <=> no time; online <=> has a time (business rule 1.8)
    CONSTRAINT chk_appt_type_time CHECK (
           (booking_type = 'WALK_IN' AND appointment_time IS NULL)
        OR (booking_type = 'ONLINE'  AND appointment_time IS NOT NULL)),
    CONSTRAINT fk_appt_patient  FOREIGN KEY (patient_id)
        REFERENCES patients (patient_id) ON DELETE RESTRICT,
    CONSTRAINT fk_appt_schedule FOREIGN KEY (schedule_id)
        REFERENCES doctor_schedules (schedule_id) ON DELETE RESTRICT
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 1.7 QUEUES: one queue per doctor per date.
--     last_token_number is a counter. It is locked while a token is
--     issued, so two simultaneous check-ins never get the same number.
-- ---------------------------------------------------------------------
CREATE TABLE queues (
    queue_id           INT       AUTO_INCREMENT PRIMARY KEY,
    doctor_id          INT       NOT NULL,
    queue_date         DATE      NOT NULL,
    status             ENUM('OPEN','PAUSED','CLOSED') DEFAULT 'OPEN',
    last_token_number  INT       NOT NULL DEFAULT 0,
    created_at         DATETIME  DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT uq_queue_doctor_date UNIQUE (doctor_id, queue_date),
    CONSTRAINT fk_queue_doctor FOREIGN KEY (doctor_id)
        REFERENCES doctors (doctor_id) ON DELETE RESTRICT
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 1.8 QUEUE_TOKENS: a patient's place in a queue, created at check-in.
--     The text "CAR1-007" is NOT stored; it is built from doctor_code
--     + token_number when needed.
-- ---------------------------------------------------------------------
CREATE TABLE queue_tokens (
    token_id         INT           AUTO_INCREMENT PRIMARY KEY,
    queue_id         INT           NOT NULL,
    appointment_id   INT           NOT NULL,
    token_number     INT           NOT NULL,
    priority         TINYINT       NOT NULL DEFAULT 0,     -- 0 = normal, 1 = emergency
    priority_reason  VARCHAR(255)  NULL,
    token_status     ENUM('WAITING','CALLED','IN_PROGRESS','COMPLETED',
                          'SKIPPED','CANCELLED','NO_SHOW','EXPIRED') DEFAULT 'WAITING',
    check_in_time    DATETIME      NOT NULL,
    called_time      DATETIME      NULL,
    CONSTRAINT uq_token_appointment UNIQUE (appointment_id),            -- max 1 token per appointment
    CONSTRAINT uq_token_queue_number UNIQUE (queue_id, token_number),   -- numbers unique inside a queue
    CONSTRAINT chk_token_priority        CHECK (priority IN (0,1)),
    CONSTRAINT chk_token_priority_reason CHECK (priority = 0 OR priority_reason IS NOT NULL),
    CONSTRAINT fk_token_queue FOREIGN KEY (queue_id)
        REFERENCES queues (queue_id) ON DELETE RESTRICT,
    CONSTRAINT fk_token_appointment FOREIGN KEY (appointment_id)
        REFERENCES appointments (appointment_id) ON DELETE RESTRICT
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 1.9 CONSULTATIONS: created when the doctor starts, finished when
--     the doctor completes. Only short notes (no full medical record).
-- ---------------------------------------------------------------------
CREATE TABLE consultations (
    consultation_id     INT       AUTO_INCREMENT PRIMARY KEY,
    token_id            INT       NOT NULL,
    start_time          DATETIME  NOT NULL,
    end_time            DATETIME  NULL,
    consultation_notes  TEXT      NULL,
    CONSTRAINT uq_consult_token UNIQUE (token_id),
    CONSTRAINT chk_consult_times CHECK (end_time IS NULL OR end_time >= start_time),
    CONSTRAINT fk_consult_token FOREIGN KEY (token_id)
        REFERENCES queue_tokens (token_id) ON DELETE RESTRICT
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 1.10 NOTIFICATIONS: in-app messages for patients.
--      ON DELETE SET NULL: if an appointment is deleted, the message
--      stays but its appointment_id becomes NULL.
-- ---------------------------------------------------------------------
CREATE TABLE notifications (
    notification_id    INT       AUTO_INCREMENT PRIMARY KEY,
    patient_id         INT       NOT NULL,
    appointment_id     INT       NULL,
    message            TEXT      NOT NULL,
    notification_type  ENUM('BOOKED','CHECKED_IN','CALLED','CANCELLED','RESCHEDULED','GENERAL') NOT NULL,
    is_read            BOOLEAN   DEFAULT FALSE,
    created_at         DATETIME  DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT fk_notif_patient FOREIGN KEY (patient_id)
        REFERENCES patients (patient_id) ON DELETE RESTRICT,
    CONSTRAINT fk_notif_appointment FOREIGN KEY (appointment_id)
        REFERENCES appointments (appointment_id) ON DELETE SET NULL
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 1.11 AUDIT_LOGS: history of important actions (BIGINT: grows fastest)
--      user_id is NULL for actions done by the system itself.
-- ---------------------------------------------------------------------
CREATE TABLE audit_logs (
    log_id       BIGINT        AUTO_INCREMENT PRIMARY KEY,
    user_id      INT           NULL,
    action       VARCHAR(50)   NOT NULL,
    table_name   VARCHAR(50)   NULL,
    record_id    INT           NULL,
    old_value    TEXT          NULL,
    new_value    TEXT          NULL,
    action_time  DATETIME      DEFAULT CURRENT_TIMESTAMP,
    description  TEXT          NULL,
    CONSTRAINT fk_audit_user FOREIGN KEY (user_id)
        REFERENCES users (user_id) ON DELETE RESTRICT
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 1.12 SYSTEM_SETTINGS: standalone key/value table (no relationships)
-- ---------------------------------------------------------------------
CREATE TABLE system_settings (
    setting_key    VARCHAR(50)   PRIMARY KEY,
    setting_value  VARCHAR(255)  NOT NULL,
    description    VARCHAR(255)  NULL,
    updated_at     DATETIME      DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP
) ENGINE=InnoDB;


/* =====================================================================
   PART 2 - INDEXES
   MySQL already indexes primary keys, UNIQUE columns and foreign keys.
   These extra indexes speed up the searches the application runs most.
   Think of an index like the index at the back of a book.
   ===================================================================== */

CREATE INDEX idx_patient_phone      ON patients (phone);                 -- find patient by phone
CREATE INDEX idx_patient_name       ON patients (full_name);             -- find patient by name
CREATE INDEX idx_schedule_date      ON doctor_schedules (available_date);
CREATE INDEX idx_token_queue_status ON queue_tokens (queue_id, token_status, priority, check_in_time);
CREATE INDEX idx_notif_patient      ON notifications (patient_id, is_read);
CREATE INDEX idx_audit_time         ON audit_logs (action_time);


/* =====================================================================
   PART 3 - VIEWS
   A view is a saved SELECT query that behaves like a read-only table.
   The Python app can simply run:  SELECT * FROM v_todays_queue;
   ===================================================================== */

-- ---------------------------------------------------------------------
-- v_todays_queue : everyone in today's doctor queues.
--   token_text      = doctor_code + '-' + 3-digit number  (e.g. CAR1-007)
--   queue_position  = place among WAITING patients:
--                     highest priority first, then earliest check-in,
--                     then lowest token number (design doc 1.8)
--   est_wait_minutes= simple estimate: patients ahead x consultation minutes
--   Position and wait are DERIVED, so they are calculated here, not stored.
-- ---------------------------------------------------------------------
CREATE VIEW v_todays_queue AS
SELECT w.*,
       CASE WHEN w.queue_position IS NOT NULL
            THEN (w.queue_position - 1) * w.consultation_duration
       END AS est_wait_minutes
FROM (
    SELECT
        q.queue_id,
        d.doctor_id,
        d.doctor_code,
        u.full_name        AS doctor_name,
        dep.department_name,
        d.consultation_duration,
        q.status           AS queue_status,
        t.token_id,
        CONCAT(d.doctor_code, '-', LPAD(t.token_number, 3, '0')) AS token_text,
        p.patient_id,
        p.full_name        AS patient_name,
        t.priority,
        t.priority_reason,
        t.token_status,
        t.check_in_time,
        CASE WHEN t.token_status = 'WAITING'
             THEN ROW_NUMBER() OVER (PARTITION BY t.queue_id, t.token_status
                                     ORDER BY t.priority DESC, t.check_in_time, t.token_number)
        END                AS queue_position
    FROM queues q
    JOIN queue_tokens t   ON t.queue_id        = q.queue_id
    JOIN appointments a   ON a.appointment_id  = t.appointment_id
    JOIN patients p       ON p.patient_id      = a.patient_id
    JOIN doctors d        ON d.doctor_id       = q.doctor_id
    JOIN users u          ON u.user_id         = d.user_id
    JOIN departments dep  ON dep.department_id = d.department_id
    WHERE q.queue_date = CURDATE()
) AS w;

-- ---------------------------------------------------------------------
-- v_appointment_details : one readable row per appointment
-- ---------------------------------------------------------------------
CREATE VIEW v_appointment_details AS
SELECT
    a.appointment_id,
    a.patient_id,
    p.full_name        AS patient_name,
    p.phone            AS patient_phone,
    u.full_name        AS doctor_name,
    dep.department_name,
    s.available_date   AS appointment_date,
    a.appointment_time,
    a.booking_type,
    a.appointment_status,
    CONCAT(d.doctor_code, '-', LPAD(t.token_number, 3, '0')) AS token_text,   -- NULL before check-in
    a.cancel_reason
FROM appointments a
JOIN patients p          ON p.patient_id      = a.patient_id
JOIN doctor_schedules s  ON s.schedule_id     = a.schedule_id
JOIN doctors d           ON d.doctor_id       = s.doctor_id
JOIN users u             ON u.user_id         = d.user_id
JOIN departments dep     ON dep.department_id = d.department_id
LEFT JOIN queue_tokens t ON t.appointment_id  = a.appointment_id;   -- LEFT JOIN: keep appointments with no token

-- ---------------------------------------------------------------------
-- v_daily_summary : dashboard numbers per date
-- ---------------------------------------------------------------------
CREATE VIEW v_daily_summary AS
SELECT
    s.available_date                              AS visit_date,
    COUNT(*)                                      AS total_appointments,
    SUM(a.booking_type = 'WALK_IN')               AS walk_ins,
    SUM(a.appointment_status = 'BOOKED')          AS still_booked,
    SUM(a.appointment_status = 'CHECKED_IN')      AS checked_in,
    SUM(a.appointment_status = 'COMPLETED')       AS completed,
    SUM(a.appointment_status = 'CANCELLED')       AS cancelled,
    SUM(a.appointment_status = 'NO_SHOW')         AS no_shows,
    SUM(a.appointment_status = 'NOT_SEEN')        AS not_seen
FROM appointments a
JOIN doctor_schedules s ON s.schedule_id = a.schedule_id
GROUP BY s.available_date;

-- ---------------------------------------------------------------------
-- v_doctor_stats : workload per doctor (all dates)
-- ---------------------------------------------------------------------
CREATE VIEW v_doctor_stats AS
SELECT
    d.doctor_id,
    d.doctor_code,
    u.full_name                                              AS doctor_name,
    dep.department_name,
    COUNT(a.appointment_id)                                  AS total_appointments,
    COALESCE(SUM(a.appointment_status = 'COMPLETED'), 0)     AS completed,
    COALESCE(SUM(a.appointment_status = 'NO_SHOW'), 0)       AS no_shows,
    ROUND(AVG(TIMESTAMPDIFF(MINUTE, c.start_time, c.end_time)), 1) AS avg_consultation_minutes
FROM doctors d
JOIN users u                   ON u.user_id         = d.user_id
JOIN departments dep           ON dep.department_id = d.department_id
LEFT JOIN doctor_schedules s   ON s.doctor_id       = d.doctor_id
LEFT JOIN appointments a       ON a.schedule_id     = s.schedule_id
LEFT JOIN queue_tokens t       ON t.appointment_id  = a.appointment_id
LEFT JOIN consultations c      ON c.token_id        = t.token_id
GROUP BY d.doctor_id, d.doctor_code, u.full_name, dep.department_name;

-- ---------------------------------------------------------------------
-- v_waiting_times : how long patients waited between check-in and call
-- ---------------------------------------------------------------------
CREATE VIEW v_waiting_times AS
SELECT
    q.queue_date,
    d.doctor_code,
    u.full_name                                                       AS doctor_name,
    COUNT(t.token_id)                                                 AS tokens_called,
    ROUND(AVG(TIMESTAMPDIFF(MINUTE, t.check_in_time, t.called_time)), 1) AS avg_wait_minutes,
    MAX(TIMESTAMPDIFF(MINUTE, t.check_in_time, t.called_time))        AS max_wait_minutes
FROM queues q
JOIN queue_tokens t ON t.queue_id  = q.queue_id
JOIN doctors d      ON d.doctor_id = q.doctor_id
JOIN users u        ON u.user_id   = d.user_id
WHERE t.called_time IS NOT NULL
GROUP BY q.queue_date, d.doctor_code, u.full_name;

-- ---------------------------------------------------------------------
-- The next 3 views were added for SECURITY (Part 5B). They let people see
-- ONLY the harmless columns they need (e.g. a patient choosing a doctor)
-- without getting access to the underlying tables.
-- ---------------------------------------------------------------------

-- v_doctor_list : active doctors and departments (FR-03). No passwords, no usernames.
CREATE VIEW v_doctor_list AS
SELECT d.doctor_id, d.doctor_code, u.full_name AS doctor_name,
       dep.department_id, dep.department_name,
       d.specialization, d.consultation_duration
FROM doctors d
JOIN users u         ON u.user_id         = d.user_id
JOIN departments dep ON dep.department_id = d.department_id
WHERE d.is_active = TRUE AND dep.is_active = TRUE;

-- v_available_schedules : bookable schedules from today onwards
CREATE VIEW v_available_schedules AS
SELECT s.schedule_id, l.doctor_id, l.doctor_code, l.doctor_name, l.department_name,
       s.available_date, s.start_time, s.end_time, s.break_start, s.break_end,
       l.consultation_duration
FROM doctor_schedules s
JOIN v_doctor_list l ON l.doctor_id = s.doctor_id
WHERE s.availability_status = 'AVAILABLE' AND s.available_date >= CURDATE();

-- v_booked_slots : which times are taken (NO patient information at all)
CREATE VIEW v_booked_slots AS
SELECT schedule_id, appointment_time
FROM appointments
WHERE active_slot IS NOT NULL;


/* =====================================================================
   PART 4 - TRIGGERS
   A trigger is code the DATABASE runs automatically when a row is
   inserted/updated/deleted. They make the status rules (design doc 4.6)
   impossible to bypass, even if a Python bug forgets to check them.

   Inside a trigger:  OLD.column = value before the change
                      NEW.column = value after the change
   SIGNAL raises an error, which cancels the statement.

   AUDIT NOTE: a trigger cannot know which app user clicked the button.
   So the Python app runs  SET @app_user_id = <user_id>;  after login
   and the audit trigger reads that session variable.
   ===================================================================== */

DELIMITER $$

-- ---------------------------------------------------------------------
-- trg_appointment_validate  (ADDED, from design doc 4.6)
--   BOOKED      -> CHECKED_IN, CANCELLED, NO_SHOW
--   CHECKED_IN  -> COMPLETED, CANCELLED, NO_SHOW, NOT_SEEN
--   anything else is a final state: no more changes.
-- ---------------------------------------------------------------------
CREATE TRIGGER trg_appointment_validate
BEFORE UPDATE ON appointments
FOR EACH ROW
BEGIN
    IF NEW.appointment_status <> OLD.appointment_status THEN
        IF NOT (CASE OLD.appointment_status
                    WHEN 'BOOKED'     THEN NEW.appointment_status IN ('CHECKED_IN','CANCELLED','NO_SHOW')
                    WHEN 'CHECKED_IN' THEN NEW.appointment_status IN ('COMPLETED','CANCELLED','NO_SHOW','NOT_SEEN')
                    ELSE 0
                END) THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'Invalid appointment status change (see allowed changes in design doc 4.6)';
        END IF;
    END IF;
END$$

-- ---------------------------------------------------------------------
-- trg_token_validate  (design doc 4.5 / 4.6)
--   1) Rejects token status changes that are not in the allowed list.
--   2) ADDED: when a token becomes CALLED
--        - the queue must be OPEN        (PAUSED/CLOSED block calling)
--        - the doctor must have no other CALLED / IN_PROGRESS token
--        - called_time is filled in automatically
-- ---------------------------------------------------------------------
CREATE TRIGGER trg_token_validate
BEFORE UPDATE ON queue_tokens
FOR EACH ROW
BEGIN
    DECLARE v_allowed      TINYINT DEFAULT 1;
    DECLARE v_queue_status VARCHAR(10);
    DECLARE v_busy         INT;

    IF NEW.token_status <> OLD.token_status THEN

        SET v_allowed = CASE OLD.token_status
            WHEN 'WAITING'     THEN NEW.token_status IN ('CALLED','SKIPPED','CANCELLED','EXPIRED')
            WHEN 'CALLED'      THEN NEW.token_status IN ('IN_PROGRESS','SKIPPED','NO_SHOW')
            WHEN 'IN_PROGRESS' THEN NEW.token_status IN ('COMPLETED')
            WHEN 'SKIPPED'     THEN NEW.token_status IN ('CALLED','CANCELLED','NO_SHOW')
            ELSE 0      -- COMPLETED, CANCELLED, NO_SHOW, EXPIRED are final
        END;

        IF v_allowed = 0 THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'Invalid token status change (see allowed changes in design doc 4.6)';
        END IF;

        IF NEW.token_status = 'CALLED' THEN
            SELECT status INTO v_queue_status FROM queues WHERE queue_id = NEW.queue_id;
            IF v_queue_status <> 'OPEN' THEN
                SIGNAL SQLSTATE '45000'
                    SET MESSAGE_TEXT = 'Queue is not OPEN: calling patients is blocked';
            END IF;

            SELECT COUNT(*) INTO v_busy
              FROM queue_tokens
             WHERE queue_id = NEW.queue_id
               AND token_id <> NEW.token_id
               AND token_status IN ('CALLED','IN_PROGRESS');
            IF v_busy > 0 THEN
                SIGNAL SQLSTATE '45000'
                    SET MESSAGE_TEXT = 'Doctor already has a CALLED or IN_PROGRESS patient';
            END IF;

            SET NEW.called_time = NOW();
        END IF;
    END IF;
END$$

-- ---------------------------------------------------------------------
-- trg_token_sync  (design doc 4.5 / 4.6)
--   When a token reaches a FINAL state, copy it to the appointment:
--   COMPLETED->COMPLETED, CANCELLED->CANCELLED, NO_SHOW->NO_SHOW,
--   EXPIRED->NOT_SEEN
-- ---------------------------------------------------------------------
CREATE TRIGGER trg_token_sync
AFTER UPDATE ON queue_tokens
FOR EACH ROW
BEGIN
    IF NEW.token_status <> OLD.token_status
       AND NEW.token_status IN ('COMPLETED','CANCELLED','NO_SHOW','EXPIRED') THEN
        UPDATE appointments
           SET appointment_status = CASE NEW.token_status
                                        WHEN 'EXPIRED' THEN 'NOT_SEEN'
                                        ELSE NEW.token_status
                                    END,
               cancelled_at = CASE WHEN NEW.token_status = 'CANCELLED'
                                   THEN NOW() ELSE cancelled_at END
         WHERE appointment_id = NEW.appointment_id;
    END IF;
END$$

-- ---------------------------------------------------------------------
-- trg_token_audit  (design doc 4.5)
--   Writes an audit_logs row (with old and new value) whenever a
--   token's status or priority changes.
-- ---------------------------------------------------------------------
CREATE TRIGGER trg_token_audit
AFTER UPDATE ON queue_tokens
FOR EACH ROW
BEGIN
    IF NEW.token_status <> OLD.token_status THEN
        INSERT INTO audit_logs (user_id, action, table_name, record_id, old_value, new_value, description)
        VALUES (@app_user_id, 'TOKEN_STATUS', 'queue_tokens', NEW.token_id,
                OLD.token_status, NEW.token_status, 'Token status changed');
    END IF;

    IF NEW.priority <> OLD.priority THEN
        INSERT INTO audit_logs (user_id, action, table_name, record_id, old_value, new_value, description)
        VALUES (@app_user_id, 'PRIORITY_CHANGE', 'queue_tokens', NEW.token_id,
                OLD.priority, NEW.priority, NEW.priority_reason);
    END IF;
END$$

DELIMITER ;


/* =====================================================================
   PART 5 - STORED PROCEDURES
   A stored procedure is a saved program that runs several SQL steps
   together. We wrap the steps in a TRANSACTION:

       START TRANSACTION;   ... several changes ...   COMMIT;

   Either ALL the changes are saved (COMMIT) or NONE are (ROLLBACK).
   Example: if token creation fails, the appointment must not stay
   marked CHECKED_IN.
   ===================================================================== */

DELIMITER $$

-- ---------------------------------------------------------------------
-- sp_issue_token  (ADDED helper - used by the two procedures below)
--   Creates the queue (first check-in of the day), takes the next token
--   number while holding a lock, inserts the token and writes the audit
--   row. It does NOT start/commit a transaction itself: the caller does.
--   Not meant to be called directly by the app.
-- ---------------------------------------------------------------------
CREATE PROCEDURE sp_issue_token (
    IN  p_appointment_id  INT,
    IN  p_user_id         INT,            -- who is doing the check-in (NULL = system)
    IN  p_priority        TINYINT,        -- 0 normal, 1 emergency
    IN  p_priority_reason VARCHAR(255),   -- required when priority = 1
    OUT p_token_id        INT,
    OUT p_token_text      VARCHAR(20)
)
BEGIN
    DECLARE v_doctor_id     INT;
    DECLARE v_doctor_code   VARCHAR(6);
    DECLARE v_doctor_active BOOLEAN;
    DECLARE v_date          DATE;
    DECLARE v_sched_status  VARCHAR(20);
    DECLARE v_queue_id      INT;
    DECLARE v_queue_status  VARCHAR(10);
    DECLARE v_last_number   INT;
    DECLARE v_new_number    INT;

    -- Step 1: find the doctor and date of this appointment
    SELECT s.doctor_id, d.doctor_code, d.is_active, s.available_date, s.availability_status
      INTO v_doctor_id, v_doctor_code, v_doctor_active, v_date, v_sched_status
      FROM appointments a
      JOIN doctor_schedules s ON s.schedule_id = a.schedule_id
      JOIN doctors d          ON d.doctor_id   = s.doctor_id
     WHERE a.appointment_id = p_appointment_id;

    IF v_date IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Appointment not found';
    END IF;
    IF v_date <> CURDATE() THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Check-in is only allowed on the appointment date';
    END IF;
    IF v_sched_status <> 'AVAILABLE' OR v_doctor_active = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Doctor is not available: check-in blocked';
    END IF;

    -- Step 2: create today's queue if this is the first check-in
    --         (if it already exists, "ON DUPLICATE KEY" simply does nothing)
    INSERT INTO queues (doctor_id, queue_date)
    VALUES (v_doctor_id, v_date)
    ON DUPLICATE KEY UPDATE doctor_id = doctor_id;

    -- Step 3: read the queue row and LOCK it (FOR UPDATE) so nobody else
    --         can take a token number until we finish
    SELECT queue_id, status, last_token_number
      INTO v_queue_id, v_queue_status, v_last_number
      FROM queues
     WHERE doctor_id = v_doctor_id AND queue_date = v_date
       FOR UPDATE;

    IF v_queue_status = 'CLOSED' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Queue is CLOSED: check-in blocked';
    END IF;       -- (PAUSED still allows check-in)

    -- Step 4: next number, save it, insert the token
    SET v_new_number = v_last_number + 1;
    UPDATE queues SET last_token_number = v_new_number WHERE queue_id = v_queue_id;

    INSERT INTO queue_tokens (queue_id, appointment_id, token_number, priority, priority_reason, check_in_time)
    VALUES (v_queue_id, p_appointment_id, v_new_number, p_priority, p_priority_reason, NOW());

    SET p_token_id   = LAST_INSERT_ID();
    SET p_token_text = CONCAT(v_doctor_code, '-', LPAD(v_new_number, 3, '0'));

    -- Step 5: audit record
    INSERT INTO audit_logs (user_id, action, table_name, record_id, new_value, description)
    VALUES (p_user_id, 'CHECK_IN', 'queue_tokens', p_token_id, p_token_text,
            CONCAT('Appointment ', p_appointment_id, ' checked in'));
END$$

-- ---------------------------------------------------------------------
-- sp_check_in  (design doc 4.5 / FR-07)
--   Check in a BOOKED appointment and issue its token - one transaction.
--   Usage:  CALL sp_check_in(appointment_id, user_id, 0, NULL, @token_id, @token_text);
--           SELECT @token_text;
-- ---------------------------------------------------------------------
CREATE PROCEDURE sp_check_in (
    IN  p_appointment_id  INT,
    IN  p_user_id         INT,
    IN  p_priority        TINYINT,
    IN  p_priority_reason VARCHAR(255),
    OUT p_token_id        INT,
    OUT p_token_text      VARCHAR(20)
)
BEGIN
    DECLARE v_status VARCHAR(20);

    -- If ANY error happens below: undo everything, then re-raise the error
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    -- Lock the appointment row so two receptionists cannot check in the same one
    SELECT appointment_status INTO v_status
      FROM appointments
     WHERE appointment_id = p_appointment_id
       FOR UPDATE;

    IF v_status IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Appointment not found';
    END IF;
    IF v_status <> 'BOOKED' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Only BOOKED appointments can be checked in';
    END IF;

    UPDATE appointments SET appointment_status = 'CHECKED_IN'
     WHERE appointment_id = p_appointment_id;

    CALL sp_issue_token(p_appointment_id, p_user_id, p_priority, p_priority_reason,
                        p_token_id, p_token_text);

    COMMIT;
END$$

-- ---------------------------------------------------------------------
-- sp_register_walk_in  (ADDED, FR-06)
--   Creates the WALK_IN appointment (already CHECKED_IN, no time) and
--   its token in ONE transaction. Needs an AVAILABLE schedule today.
--   Usage:  CALL sp_register_walk_in(patient_id, doctor_id, user_id, 0, NULL,
--                                    @appt_id, @token_id, @token_text);
-- ---------------------------------------------------------------------
CREATE PROCEDURE sp_register_walk_in (
    IN  p_patient_id      INT,
    IN  p_doctor_id       INT,
    IN  p_user_id         INT,
    IN  p_priority        TINYINT,
    IN  p_priority_reason VARCHAR(255),
    OUT p_appointment_id  INT,
    OUT p_token_id        INT,
    OUT p_token_text      VARCHAR(20)
)
BEGIN
    DECLARE v_schedule_id INT;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    SELECT schedule_id INTO v_schedule_id
      FROM doctor_schedules
     WHERE doctor_id = p_doctor_id
       AND available_date = CURDATE()
       AND availability_status = 'AVAILABLE';

    IF v_schedule_id IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Doctor has no AVAILABLE schedule today: walk-in not possible';
    END IF;

    INSERT INTO appointments (patient_id, schedule_id, appointment_time, booking_type, appointment_status)
    VALUES (p_patient_id, v_schedule_id, NULL, 'WALK_IN', 'CHECKED_IN');
    SET p_appointment_id = LAST_INSERT_ID();

    CALL sp_issue_token(p_appointment_id, p_user_id, p_priority, p_priority_reason,
                        p_token_id, p_token_text);

    COMMIT;
END$$

DELIMITER ;


/* =====================================================================
   PART 5B - SECURITY: AUTHENTICATION AND AUTHORIZATION
   =====================================================================
   Two different questions:
     AUTHENTICATION = "WHO are you?"        (proving identity: login)
     AUTHORIZATION  = "WHAT may you do?"    (permissions)

   There are TWO layers, and a real system needs both:

   LAYER 1 - the application login (already in the design)
     Staff and patients log in to the Streamlit app with a username and
     password. The password is stored only as a bcrypt/Argon2 HASH in
     users.password_hash. Python checks it and remembers the user's role.

   LAYER 2 - the database itself (added in this part)
     The Python app connects to MySQL using a MySQL account. We create
     ONE account per role, each with only the permissions that role needs
     ("least privilege"):
         app_admin     -> role_admin
         app_reception -> role_receptionist
         app_doctor    -> role_doctor
         app_patient   -> role_patient
         app_auth      -> role_auth       (used ONLY before login, see below)
     Login happens in two steps: (1) Python connects as app_auth, which can
     do exactly two things: look up a login (sp_get_login) and register a
     new patient. Python checks the password hash. (2) Python then opens
     the connection that matches the user's role.
     This is why sp_get_login is NOT granted to the four role accounts: a
     logged-in patient must not be able to fetch other users' hashes.
     Why bother? If the app has a bug or an SQL-injection hole in the
     patient screens, the attacker is still limited to what app_patient
     is allowed to do: they cannot read password hashes, cannot read other
     patients' records and cannot delete anything.

   KEY IDEAS USED BELOW
     * MySQL ROLE  = a named bundle of privileges. We GRANT privileges to
       the role, then give the role to the account.
     * Column-level GRANT: e.g. admin may read users.username but NOT
       users.password_hash.
     * NOBODY gets DELETE. The design says records are deactivated, never
       deleted, so the database enforces it.
     * Views and procedures run with the privileges of their creator
       (SQL SECURITY DEFINER). So giving someone SELECT on a view, or
       EXECUTE on a procedure, exposes ONLY what that view/procedure shows,
       not the tables underneath. Triggers work the same way, which is why
       an account that can only UPDATE a token's status can still cause the
       audit log to be written.
     * Patients get NO table access at all. They can only call small
       procedures that always filter by the patient_id and check ownership.

   HONEST LIMITS (tell your teacher/team)
     * All doctors share ONE MySQL account (same for receptionists), so MySQL
       cannot stop doctor A from reading doctor B's queue. "Doctor sees only
       their own queue" and "patient_id comes from the logged-in session"
       are enforced in the Python service layer (design doc 1.5). The
       database layer limits the damage if Python is bypassed or buggy.
     * The passwords below are PLACEHOLDERS. Change them, and in real use
       keep them in environment variables, never in source code or Git.
   ===================================================================== */

DELIMITER $$

-- ---------------------------------------------------------------------
-- 5B.1  Procedures that the PATIENT account (and login) are allowed to use
-- ---------------------------------------------------------------------

-- Login lookup. Returns the stored hash so PYTHON can verify the password
-- with bcrypt. Only this procedure can read password_hash: no role may
-- SELECT it directly from the table.
CREATE PROCEDURE sp_get_login (IN p_username VARCHAR(50))
SQL SECURITY DEFINER
BEGIN
    SELECT u.user_id, u.username, u.password_hash, u.full_name, u.role, u.is_active,
           p.patient_id, d.doctor_id
      FROM users u
      LEFT JOIN patients p ON p.user_id = u.user_id
      LEFT JOIN doctors  d ON d.user_id = u.user_id
     WHERE u.username = p_username;
END$$

-- Patient self-registration (FR-01). The role is FIXED to 'PATIENT' inside
-- the procedure, so nobody can register themselves as an ADMIN.
CREATE PROCEDURE sp_register_patient_account (
    IN  p_username       VARCHAR(50),
    IN  p_password_hash  VARCHAR(255),   -- hash made by Python, never the real password
    IN  p_full_name      VARCHAR(100),
    IN  p_date_of_birth  DATE,
    IN  p_gender         VARCHAR(10),    -- MALE / FEMALE / OTHER / UNKNOWN (NULL = UNKNOWN)
    IN  p_phone          VARCHAR(15),
    IN  p_email          VARCHAR(100),
    OUT p_user_id        INT,
    OUT p_patient_id     INT
)
SQL SECURITY DEFINER
BEGIN
    DECLARE EXIT HANDLER FOR 1062      -- 1062 = duplicate value
    BEGIN
        ROLLBACK;
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Username already taken';
    END;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;
    INSERT INTO users (username, password_hash, full_name, role)
    VALUES (p_username, p_password_hash, p_full_name, 'PATIENT');
    SET p_user_id = LAST_INSERT_ID();

    INSERT INTO patients (user_id, full_name, date_of_birth, gender, phone, email)
    VALUES (p_user_id, p_full_name, p_date_of_birth, COALESCE(p_gender, 'UNKNOWN'), p_phone, p_email);
    SET p_patient_id = LAST_INSERT_ID();
    COMMIT;
END$$

-- Book an online appointment (FR-05). Checks the doctor is available, the
-- time is a real slot (inside working hours, not in the break, on the
-- slot grid) and the patient has no other active booking with that
-- doctor that day. The UNIQUE key on (schedule_id, active_slot) blocks
-- double booking.
CREATE PROCEDURE sp_book_appointment (
    IN  p_patient_id      INT,
    IN  p_schedule_id     INT,
    IN  p_time            TIME,
    OUT p_appointment_id  INT
)
SQL SECURITY DEFINER
BEGIN
    DECLARE v_count    INT DEFAULT 0;
    DECLARE v_date     DATE;
    DECLARE v_start    TIME;
    DECLARE v_end      TIME;
    DECLARE v_bstart   TIME;
    DECLARE v_bend     TIME;
    DECLARE v_status   VARCHAR(20);
    DECLARE v_active   BOOLEAN;
    DECLARE v_duration INT;

    DECLARE EXIT HANDLER FOR 1062
    BEGIN
        ROLLBACK;
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'That time slot is already booked';
    END;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    IF p_time IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Appointment time is required';
    END IF;

    SELECT COUNT(*) INTO v_count FROM patients WHERE patient_id = p_patient_id;
    IF v_count = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Patient not found';
    END IF;

    SELECT s.available_date, s.start_time, s.end_time, s.break_start, s.break_end,
           s.availability_status, d.is_active, d.consultation_duration
      INTO v_date, v_start, v_end, v_bstart, v_bend, v_status, v_active, v_duration
      FROM doctor_schedules s
      JOIN doctors d ON d.doctor_id = s.doctor_id
     WHERE s.schedule_id = p_schedule_id;

    IF v_date IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Schedule not found';
    END IF;
    IF v_status <> 'AVAILABLE' OR v_active = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Doctor is not available on this date';
    END IF;
    IF v_date < CURDATE() THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Cannot book a past date';
    END IF;
    IF p_time < v_start OR p_time >= v_end THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Time is outside the doctor working hours';
    END IF;
    IF v_bstart IS NOT NULL AND p_time >= v_bstart AND p_time < v_bend THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Time falls inside the doctor break';
    END IF;
    IF (TIME_TO_SEC(p_time) - TIME_TO_SEC(v_start)) MOD (v_duration * 60) <> 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Time is not a valid slot start time';
    END IF;

    SELECT COUNT(*) INTO v_count
      FROM appointments
     WHERE patient_id = p_patient_id AND schedule_id = p_schedule_id
       AND appointment_status IN ('BOOKED','CHECKED_IN');
    IF v_count > 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Patient already has an active appointment with this doctor on this date';
    END IF;

    START TRANSACTION;
    INSERT INTO appointments (patient_id, schedule_id, appointment_time, booking_type)
    VALUES (p_patient_id, p_schedule_id, p_time, 'ONLINE');
    SET p_appointment_id = LAST_INSERT_ID();

    INSERT INTO notifications (patient_id, appointment_id, message, notification_type)
    VALUES (p_patient_id, p_appointment_id,
            CONCAT('Your appointment is booked for ', v_date, ' at ', TIME_FORMAT(p_time, '%H:%i'), '.'),
            'BOOKED');
    COMMIT;
END$$

-- Cancel the patient's OWN appointment (FR-10). The check
-- "patient_id matches" is what stops one patient cancelling another's.
CREATE PROCEDURE sp_cancel_my_appointment (
    IN p_patient_id      INT,
    IN p_appointment_id  INT,
    IN p_reason          VARCHAR(255)
)
SQL SECURITY DEFINER
BEGIN
    DECLARE v_owner   INT;
    DECLARE v_status  VARCHAR(20);
    DECLARE v_user_id INT;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    IF p_reason IS NULL OR TRIM(p_reason) = '' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'A cancellation reason is required';
    END IF;

    START TRANSACTION;
    SELECT patient_id, appointment_status INTO v_owner, v_status
      FROM appointments
     WHERE appointment_id = p_appointment_id
       FOR UPDATE;

    -- Same message for "does not exist" and "belongs to someone else",
    -- so an attacker cannot discover which appointment ids exist.
    IF v_owner IS NULL OR v_owner <> p_patient_id THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Appointment not found for this patient';
    END IF;
    IF v_status <> 'BOOKED' THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Only BOOKED appointments can be cancelled online. Please contact reception.';
    END IF;

    UPDATE appointments
       SET appointment_status = 'CANCELLED', cancelled_at = NOW(), cancel_reason = p_reason
     WHERE appointment_id = p_appointment_id;

    INSERT INTO notifications (patient_id, appointment_id, message, notification_type)
    VALUES (p_patient_id, p_appointment_id, 'Your appointment has been cancelled.', 'CANCELLED');

    SELECT user_id INTO v_user_id FROM patients WHERE patient_id = p_patient_id;
    INSERT INTO audit_logs (user_id, action, table_name, record_id, old_value, new_value, description)
    VALUES (v_user_id, 'CANCEL_APPOINTMENT', 'appointments', p_appointment_id,
            'BOOKED', 'CANCELLED', p_reason);
    COMMIT;
END$$

-- "My appointments" - always filtered by the patient id
CREATE PROCEDURE sp_my_appointments (IN p_patient_id INT)
SQL SECURITY DEFINER
BEGIN
    SELECT appointment_id, doctor_name, department_name, appointment_date,
           appointment_time, booking_type, appointment_status, token_text, cancel_reason
      FROM v_appointment_details
     WHERE patient_id = p_patient_id
     ORDER BY appointment_date DESC, appointment_time DESC;
END$$

-- "My token and queue position" for today
CREATE PROCEDURE sp_my_queue_status (IN p_patient_id INT)
SQL SECURITY DEFINER
BEGIN
    SELECT token_text, doctor_name, department_name, token_status,
           queue_position, est_wait_minutes
      FROM v_todays_queue
     WHERE patient_id = p_patient_id
       AND token_status IN ('WAITING','CALLED','IN_PROGRESS','SKIPPED');
END$$

-- "My notifications" (set p_unread_only to 1 for unread only)
CREATE PROCEDURE sp_my_notifications (IN p_patient_id INT, IN p_unread_only BOOLEAN)
SQL SECURITY DEFINER
BEGIN
    SELECT notification_id, message, notification_type, is_read, created_at
      FROM notifications
     WHERE patient_id = p_patient_id
       AND (p_unread_only = 0 OR is_read = 0)
     ORDER BY created_at DESC, notification_id DESC;
END$$

DELIMITER ;

-- ---------------------------------------------------------------------
-- 5B.2  Clean up first, so the file can be re-run
--       (accounts and roles belong to the whole MySQL server, not to
--        one database, so DROP DATABASE does not remove them)
-- ---------------------------------------------------------------------
DROP USER IF EXISTS 'app_admin'@'localhost', 'app_reception'@'localhost',
                    'app_doctor'@'localhost', 'app_patient'@'localhost', 'app_auth'@'localhost';
DROP ROLE IF EXISTS 'role_admin', 'role_receptionist', 'role_doctor', 'role_patient', 'role_auth';

-- ---------------------------------------------------------------------
-- 5B.3  AUTHENTICATION: the 4 database accounts the Python app uses
--       'localhost' means "only from the same computer as MySQL".
--       CHANGE these passwords. Keep them in environment variables.
-- ---------------------------------------------------------------------
CREATE USER 'app_admin'@'localhost'     IDENTIFIED BY 'Change_Me_Admin#1';
CREATE USER 'app_reception'@'localhost' IDENTIFIED BY 'Change_Me_Reception#1';
CREATE USER 'app_doctor'@'localhost'    IDENTIFIED BY 'Change_Me_Doctor#1';
CREATE USER 'app_patient'@'localhost'   IDENTIFIED BY 'Change_Me_Patient#1';
CREATE USER 'app_auth'@'localhost'      IDENTIFIED BY 'Change_Me_Auth#1';      -- pre-login only

-- ---------------------------------------------------------------------
-- 5B.4  AUTHORIZATION: roles = bundles of permissions
-- ---------------------------------------------------------------------
CREATE ROLE 'role_admin', 'role_receptionist', 'role_doctor', 'role_patient', 'role_auth';

-- ===== AUTH (pre-login): can ONLY look up a login and register a patient.
--       No table access whatsoever.
GRANT EXECUTE ON PROCEDURE hospital_queue_db.sp_get_login                TO 'role_auth';
GRANT EXECUTE ON PROCEDURE hospital_queue_db.sp_register_patient_account TO 'role_auth';

-- ===== ADMIN: manages master data and staff; can read everything EXCEPT
--       password hashes and doctors' consultation notes. Cannot delete.
GRANT SELECT ON hospital_queue_db.departments      TO 'role_admin';
GRANT SELECT ON hospital_queue_db.doctors          TO 'role_admin';
GRANT SELECT ON hospital_queue_db.doctor_schedules TO 'role_admin';
GRANT SELECT ON hospital_queue_db.patients         TO 'role_admin';
GRANT SELECT ON hospital_queue_db.appointments     TO 'role_admin';
GRANT SELECT ON hospital_queue_db.queues           TO 'role_admin';
GRANT SELECT ON hospital_queue_db.queue_tokens     TO 'role_admin';
GRANT SELECT ON hospital_queue_db.notifications    TO 'role_admin';
GRANT SELECT ON hospital_queue_db.audit_logs       TO 'role_admin';
GRANT SELECT ON hospital_queue_db.system_settings  TO 'role_admin';
GRANT SELECT (user_id, username, full_name, role, is_active, created_at)
      ON hospital_queue_db.users                   TO 'role_admin';            -- NOT password_hash
GRANT SELECT (consultation_id, token_id, start_time, end_time)
      ON hospital_queue_db.consultations           TO 'role_admin';            -- NOT consultation_notes
GRANT INSERT ON hospital_queue_db.users            TO 'role_admin';            -- create staff accounts
GRANT UPDATE (full_name, role, is_active, password_hash)
      ON hospital_queue_db.users                   TO 'role_admin';            -- deactivate / reset password
GRANT INSERT, UPDATE ON hospital_queue_db.departments      TO 'role_admin';
GRANT INSERT, UPDATE ON hospital_queue_db.doctors          TO 'role_admin';
GRANT INSERT, UPDATE ON hospital_queue_db.doctor_schedules TO 'role_admin';
GRANT INSERT, UPDATE ON hospital_queue_db.system_settings  TO 'role_admin';
GRANT SELECT ON hospital_queue_db.v_todays_queue         TO 'role_admin';
GRANT SELECT ON hospital_queue_db.v_appointment_details  TO 'role_admin';
GRANT SELECT ON hospital_queue_db.v_daily_summary        TO 'role_admin';
GRANT SELECT ON hospital_queue_db.v_doctor_stats         TO 'role_admin';
GRANT SELECT ON hospital_queue_db.v_waiting_times        TO 'role_admin';
GRANT SELECT ON hospital_queue_db.v_doctor_list          TO 'role_admin';
GRANT SELECT ON hospital_queue_db.v_available_schedules  TO 'role_admin';

-- ===== RECEPTIONIST: patients, appointments, check-in, walk-ins,
--       emergency priority, queue monitoring. No access to users,
--       consultation notes, audit logs or settings.
GRANT SELECT, INSERT, UPDATE ON hospital_queue_db.patients      TO 'role_receptionist';
GRANT SELECT, INSERT, UPDATE ON hospital_queue_db.appointments  TO 'role_receptionist';
GRANT SELECT, INSERT         ON hospital_queue_db.notifications TO 'role_receptionist';
GRANT SELECT ON hospital_queue_db.doctor_schedules TO 'role_receptionist';
GRANT SELECT ON hospital_queue_db.doctors          TO 'role_receptionist';
GRANT SELECT ON hospital_queue_db.departments      TO 'role_receptionist';
GRANT SELECT ON hospital_queue_db.queues           TO 'role_receptionist';
GRANT SELECT ON hospital_queue_db.queue_tokens     TO 'role_receptionist';
GRANT UPDATE (token_status, priority, priority_reason)
      ON hospital_queue_db.queue_tokens            TO 'role_receptionist';     -- cancel, no-show, emergency priority
GRANT UPDATE (status) ON hospital_queue_db.queues  TO 'role_receptionist';     -- pause / reopen queue
GRANT SELECT ON hospital_queue_db.v_todays_queue         TO 'role_receptionist';
GRANT SELECT ON hospital_queue_db.v_appointment_details  TO 'role_receptionist';
GRANT SELECT ON hospital_queue_db.v_doctor_list          TO 'role_receptionist';
GRANT SELECT ON hospital_queue_db.v_available_schedules  TO 'role_receptionist';
GRANT SELECT ON hospital_queue_db.v_booked_slots         TO 'role_receptionist';
GRANT EXECUTE ON PROCEDURE hospital_queue_db.sp_book_appointment   TO 'role_receptionist';   -- book on a patient's behalf
GRANT EXECUTE ON PROCEDURE hospital_queue_db.sp_check_in           TO 'role_receptionist';
GRANT EXECUTE ON PROCEDURE hospital_queue_db.sp_register_walk_in   TO 'role_receptionist';

-- ===== DOCTOR: works the queue and writes consultations. Sees only a few
--       patient columns (no phone, email or address).
GRANT SELECT (patient_id, full_name, date_of_birth, gender)
      ON hospital_queue_db.patients                TO 'role_doctor';
GRANT SELECT ON hospital_queue_db.queues           TO 'role_doctor';
GRANT SELECT ON hospital_queue_db.queue_tokens     TO 'role_doctor';
GRANT UPDATE (token_status, priority, priority_reason)
      ON hospital_queue_db.queue_tokens            TO 'role_doctor';           -- call, start, complete, skip, recall
GRANT UPDATE (status) ON hospital_queue_db.queues  TO 'role_doctor';           -- pause / close own queue
GRANT SELECT, INSERT, UPDATE ON hospital_queue_db.consultations TO 'role_doctor';
GRANT SELECT ON hospital_queue_db.doctor_schedules TO 'role_doctor';
GRANT UPDATE (availability_status)
      ON hospital_queue_db.doctor_schedules        TO 'role_doctor';           -- own availability
GRANT SELECT ON hospital_queue_db.v_todays_queue         TO 'role_doctor';
GRANT SELECT ON hospital_queue_db.v_appointment_details  TO 'role_doctor';
GRANT SELECT ON hospital_queue_db.v_doctor_list          TO 'role_doctor';

-- ===== PATIENT (after login): NO table access at all. Only views with
--       harmless columns and the safe procedures from 5B.1.
GRANT SELECT ON hospital_queue_db.v_doctor_list          TO 'role_patient';
GRANT SELECT ON hospital_queue_db.v_available_schedules  TO 'role_patient';
GRANT SELECT ON hospital_queue_db.v_booked_slots         TO 'role_patient';
GRANT EXECUTE ON PROCEDURE hospital_queue_db.sp_book_appointment          TO 'role_patient';
GRANT EXECUTE ON PROCEDURE hospital_queue_db.sp_cancel_my_appointment     TO 'role_patient';
GRANT EXECUTE ON PROCEDURE hospital_queue_db.sp_my_appointments           TO 'role_patient';
GRANT EXECUTE ON PROCEDURE hospital_queue_db.sp_my_queue_status           TO 'role_patient';
GRANT EXECUTE ON PROCEDURE hospital_queue_db.sp_my_notifications          TO 'role_patient';

-- ---------------------------------------------------------------------
-- 5B.5  Give each account its role and switch the role on at login
-- ---------------------------------------------------------------------
GRANT 'role_admin'        TO 'app_admin'@'localhost';
GRANT 'role_receptionist' TO 'app_reception'@'localhost';
GRANT 'role_doctor'       TO 'app_doctor'@'localhost';
GRANT 'role_patient'      TO 'app_patient'@'localhost';
GRANT 'role_auth'         TO 'app_auth'@'localhost';

SET DEFAULT ROLE 'role_admin'        TO 'app_admin'@'localhost';
SET DEFAULT ROLE 'role_receptionist' TO 'app_reception'@'localhost';
SET DEFAULT ROLE 'role_doctor'       TO 'app_doctor'@'localhost';
SET DEFAULT ROLE 'role_patient'      TO 'app_patient'@'localhost';
SET DEFAULT ROLE 'role_auth'         TO 'app_auth'@'localhost';


/* =====================================================================
   PART 6 - SAMPLE DATA
   Fictional people only. Dates use CURDATE() so the data is always
   "today" and "tomorrow" whenever you run the file.
   ===================================================================== */

-- Default settings (design doc 4.7)
INSERT INTO system_settings (setting_key, setting_value, description) VALUES
 ('default_consultation_minutes', '10',    'Default minutes per consultation'),
 ('late_grace_minutes',           '15',    'Minutes a patient may be late'),
 ('no_show_wait_minutes',         '10',    'Minutes to wait after calling before NO_SHOW'),
 ('avg_sample_size',              '20',    'Recent consultations used for average time'),
 ('queue_open_time',              '08:00', 'Time the queues open each day');

-- Users: 1 admin, 2 receptionists, 6 doctors, 2 patient accounts.
-- The hashes below are DUMMY text. Real hashes are created by Python (bcrypt).
INSERT INTO users (user_id, username, password_hash, full_name, role) VALUES
 (1,  'admin',       'DUMMY_HASH_replace_with_bcrypt', 'System Administrator', 'ADMIN'),
 (2,  'reception1',  'DUMMY_HASH_replace_with_bcrypt', 'Anitha Nair',          'RECEPTIONIST'),
 (3,  'reception2',  'DUMMY_HASH_replace_with_bcrypt', 'Biju Thomas',          'RECEPTIONIST'),
 (4,  'dr_menon',    'DUMMY_HASH_replace_with_bcrypt', 'Dr. Suresh Menon',     'DOCTOR'),
 (5,  'dr_pillai',   'DUMMY_HASH_replace_with_bcrypt', 'Dr. Latha Pillai',     'DOCTOR'),
 (6,  'dr_kumar',    'DUMMY_HASH_replace_with_bcrypt', 'Dr. Ravi Kumar',       'DOCTOR'),
 (7,  'dr_joseph',   'DUMMY_HASH_replace_with_bcrypt', 'Dr. Mary Joseph',      'DOCTOR'),
 (8,  'dr_nair',     'DUMMY_HASH_replace_with_bcrypt', 'Dr. Arun Nair',        'DOCTOR'),
 (9,  'dr_rahman',   'DUMMY_HASH_replace_with_bcrypt', 'Dr. Fathima Rahman',   'DOCTOR'),
 (10, 'pat_meera',   'DUMMY_HASH_replace_with_bcrypt', 'Meera Das',            'PATIENT'),
 (11, 'pat_rahul',   'DUMMY_HASH_replace_with_bcrypt', 'Rahul Varma',          'PATIENT');

INSERT INTO departments (department_id, department_name, description) VALUES
 (1, 'Cardiology',       'Heart and blood vessels'),
 (2, 'General Medicine', 'General health problems'),
 (3, 'Orthopedics',      'Bones and joints'),
 (4, 'Pediatrics',       'Children''s health'),
 (5, 'Dermatology',      'Skin problems');

INSERT INTO doctors (doctor_id, user_id, department_id, doctor_code, specialization, consultation_duration) VALUES
 (1, 4, 1, 'CAR1', 'Cardiologist',       15),
 (2, 5, 1, 'CAR2', 'Cardiologist',       15),
 (3, 6, 2, 'GEN1', 'General Physician',  10),
 (4, 7, 3, 'ORT1', 'Orthopedic Surgeon', 20),
 (5, 8, 4, 'PED1', 'Pediatrician',       10),
 (6, 9, 5, 'DER1', 'Dermatologist',      10);

-- Patients 1-2 have login accounts; patient 8 is an unidentified walk-in
INSERT INTO patients (patient_id, user_id, full_name, date_of_birth, gender, phone, is_unidentified) VALUES
 (1, 10,   'Meera Das',            '1990-04-12', 'FEMALE',  '9876500001', FALSE),
 (2, 11,   'Rahul Varma',          '1985-09-30', 'MALE',    '9876500002', FALSE),
 (3, NULL, 'Anil Kumar',           '1972-01-05', 'MALE',    '9876500003', FALSE),
 (4, NULL, 'Sheela Mathew',        '1968-11-23', 'FEMALE',  '9876500004', FALSE),
 (5, NULL, 'Joby George',          '2001-06-18', 'MALE',    '9876500005', FALSE),
 (6, NULL, 'Nisha Raj',            '1995-02-27', 'FEMALE',  '9876500006', FALSE),
 (7, NULL, 'Vishnu Prasad',        '1979-12-02', 'MALE',    '9876500007', FALSE),
 (8, NULL, 'Unidentified Patient', NULL,         'UNKNOWN', NULL,         TRUE);

-- Doctor schedules: today = CURDATE(), tomorrow = CURDATE() + 1 day
INSERT INTO doctor_schedules
    (schedule_id, doctor_id, available_date, start_time, end_time, break_start, break_end, availability_status) VALUES
 (1, 1, CURDATE(),                          '09:00:00', '13:00:00', '11:00:00', '11:15:00', 'AVAILABLE'),  -- CAR1 today
 (2, 2, CURDATE(),                          '09:00:00', '13:00:00', NULL,       NULL,       'AVAILABLE'),  -- CAR2 today
 (3, 3, CURDATE(),                          '09:00:00', '17:00:00', '13:00:00', '14:00:00', 'AVAILABLE'),  -- GEN1 today
 (4, 4, CURDATE(),                          '10:00:00', '14:00:00', NULL,       NULL,       'ON_LEAVE'),   -- ORT1 on leave today
 (5, 1, DATE_ADD(CURDATE(), INTERVAL 1 DAY),'09:00:00', '13:00:00', '11:00:00', '11:15:00', 'AVAILABLE'),  -- CAR1 tomorrow
 (6, 3, DATE_ADD(CURDATE(), INTERVAL 1 DAY),'09:00:00', '17:00:00', NULL,       NULL,       'AVAILABLE');  -- GEN1 tomorrow

-- Online appointments (ids 1-6 are given by AUTO_INCREMENT in this order)
INSERT INTO appointments (patient_id, schedule_id, appointment_time, booking_type) VALUES
 (1, 1, '09:00:00', 'ONLINE'),   -- appt 1: Meera  -> CAR1 today 09:00
 (2, 1, '09:15:00', 'ONLINE'),   -- appt 2: Rahul  -> CAR1 today 09:15
 (3, 1, '09:30:00', 'ONLINE'),   -- appt 3: Anil   -> CAR1 today 09:30
 (4, 3, '09:00:00', 'ONLINE'),   -- appt 4: Sheela -> GEN1 today 09:00
 (5, 5, '09:00:00', 'ONLINE'),   -- appt 5: Joby   -> CAR1 TOMORROW 09:00
 (6, 1, '09:45:00', 'ONLINE');   -- appt 6: Nisha  -> CAR1 today 09:45 (will be cancelled in the tests)

INSERT INTO notifications (patient_id, appointment_id, message, notification_type) VALUES
 (1, 1, 'Your appointment with Dr. Suresh Menon is booked for 09:00.', 'BOOKED'),
 (2, 2, 'Your appointment with Dr. Suresh Menon is booked for 09:15.', 'BOOKED');


/* =====================================================================
   PART 7 - TESTS
   ---------------------------------------------------------------------
   How the tests work (you do not need to understand the helper code):

     CALL sp_assert('name', <condition>);
         records PASS if the condition is TRUE, otherwise FAIL.

     CALL sp_expect_error('name', "<SQL that SHOULD fail>");
         runs the SQL; records PASS if MySQL rejects it (that is
         what we want: a constraint, trigger or procedure said NO),
         and FAIL if the SQL was wrongly accepted. The error message
         MySQL gave is saved in the 'detail' column.

   Results are stored in the table test_results (shown at the end).
   ===================================================================== */

CREATE TABLE test_results (
    test_no    INT           AUTO_INCREMENT PRIMARY KEY,
    test_name  VARCHAR(150)  NOT NULL,
    result     ENUM('PASS','FAIL') NOT NULL,
    detail     VARCHAR(500)  NULL
) ENGINE=InnoDB;

DELIMITER $$

CREATE PROCEDURE sp_assert (IN p_name VARCHAR(150), IN p_condition TINYINT)
BEGIN
    INSERT INTO test_results (test_name, result, detail)
    VALUES (p_name,
            IF(p_condition = 1, 'PASS', 'FAIL'),
            IF(p_condition = 1, 'Condition was true', 'Condition was false or NULL'));
END$$

CREATE PROCEDURE sp_expect_error (IN p_name VARCHAR(150), IN p_sql TEXT)
BEGIN
    DECLARE v_failed TINYINT DEFAULT 0;
    DECLARE v_msg    VARCHAR(500) DEFAULT '';

    BEGIN
        -- If the SQL raises an error, remember the message and leave this inner block.
        -- (1265 = "Data truncated": MySQL reports an invalid ENUM value with this code.)
        DECLARE EXIT HANDLER FOR SQLEXCEPTION, 1265
        BEGIN
            GET DIAGNOSTICS CONDITION 1 v_msg = MESSAGE_TEXT;
            SET v_failed = 1;
        END;

        SET @test_sql = p_sql;
        PREPARE stmt FROM @test_sql;
        EXECUTE stmt;
        DEALLOCATE PREPARE stmt;
    END;

    INSERT INTO test_results (test_name, result, detail)
    VALUES (p_name,
            IF(v_failed = 1, 'PASS', 'FAIL'),
            IF(v_failed = 1, CONCAT('Rejected as expected: ', v_msg),
                             'ERROR EXPECTED BUT STATEMENT WAS ACCEPTED'));
END$$

DELIMITER ;


-- ---------------------------------------------------------------------
-- 7.1  STRUCTURE TESTS - does everything in the design exist?
-- ---------------------------------------------------------------------
CALL sp_assert('T01 12 base tables exist',
    (SELECT COUNT(*) FROM information_schema.tables
      WHERE table_schema = DATABASE() AND table_type = 'BASE TABLE'
        AND table_name <> 'test_results') = 12);

CALL sp_assert('T02 all 12 tables use InnoDB',
    (SELECT COUNT(*) FROM information_schema.tables
      WHERE table_schema = DATABASE() AND table_type = 'BASE TABLE'
        AND table_name <> 'test_results' AND engine = 'InnoDB') = 12);

CALL sp_assert('T03 8 views exist (5 from the plan + 3 for security)',
    (SELECT COUNT(*) FROM information_schema.views WHERE table_schema = DATABASE()) = 8);

CALL sp_assert('T04 4 triggers exist',
    (SELECT COUNT(*) FROM information_schema.triggers WHERE trigger_schema = DATABASE()) = 4);

CALL sp_assert('T05 the 3 check-in procedures and the 7 patient/login procedures exist',
    (SELECT COUNT(*) FROM information_schema.routines
      WHERE routine_schema = DATABASE() AND routine_type = 'PROCEDURE'
        AND routine_name IN ('sp_check_in','sp_issue_token','sp_register_walk_in',
                             'sp_get_login','sp_register_patient_account','sp_book_appointment',
                             'sp_cancel_my_appointment','sp_my_appointments',
                             'sp_my_queue_status','sp_my_notifications')) = 10);

CALL sp_assert('T06 the 6 extra indexes exist',
    (SELECT COUNT(DISTINCT index_name) FROM information_schema.statistics
      WHERE table_schema = DATABASE()
        AND index_name IN ('idx_patient_phone','idx_patient_name','idx_schedule_date',
                           'idx_token_queue_status','idx_notif_patient','idx_audit_time')) = 6);

CALL sp_assert('T07 sample data loaded (11 users, 6 doctors, 8 patients, 6 appointments, 5 settings)',
    (SELECT COUNT(*) FROM users) = 11 AND (SELECT COUNT(*) FROM doctors) = 6
    AND (SELECT COUNT(*) FROM patients) = 8 AND (SELECT COUNT(*) FROM appointments) = 6
    AND (SELECT COUNT(*) FROM system_settings) = 5);

CALL sp_assert('T08 generated column active_slot copies the time of appointment 1',
    (SELECT active_slot = '09:00:00' FROM appointments WHERE appointment_id = 1));


-- ---------------------------------------------------------------------
-- 7.2  CONSTRAINT TESTS - bad data must be REJECTED
-- ---------------------------------------------------------------------
-- USERS / PATIENTS
CALL sp_expect_error('E01 duplicate username',
    "INSERT INTO users (username, password_hash, full_name, role) VALUES ('admin','x','Copy Cat','ADMIN')");
CALL sp_expect_error('E02 role must be one of the 4 allowed values',
    "INSERT INTO users (username, password_hash, full_name, role) VALUES ('jan1','x','Janitor','JANITOR')");
CALL sp_expect_error('E03 patient full_name cannot be NULL',
    "INSERT INTO patients (full_name) VALUES (NULL)");

-- DOCTORS
CALL sp_expect_error('E04 duplicate doctor_code',
    "INSERT INTO doctors (user_id, department_id, doctor_code) VALUES (1, 1, 'CAR1')");
CALL sp_expect_error('E05 one user cannot be two doctors',
    "INSERT INTO doctors (user_id, department_id, doctor_code) VALUES (4, 1, 'NEW1')");
CALL sp_expect_error('E06 consultation_duration must be > 0',
    "INSERT INTO doctors (user_id, department_id, doctor_code, consultation_duration) VALUES (1, 1, 'TST1', 0)");
CALL sp_expect_error('E07 doctor needs an existing department (foreign key)',
    "INSERT INTO doctors (user_id, department_id, doctor_code) VALUES (1, 99, 'TST2')");

-- DOCTOR_SCHEDULES
CALL sp_expect_error('E08 schedule end_time must be after start_time',
    "INSERT INTO doctor_schedules (doctor_id, available_date, start_time, end_time) VALUES (5, CURDATE(), '12:00:00', '09:00:00')");
CALL sp_expect_error('E09 break needs both start and end',
    "INSERT INTO doctor_schedules (doctor_id, available_date, start_time, end_time, break_start) VALUES (5, CURDATE(), '09:00:00', '13:00:00', '11:00:00')");
CALL sp_expect_error('E10 break_end must be after break_start',
    "INSERT INTO doctor_schedules (doctor_id, available_date, start_time, end_time, break_start, break_end) VALUES (5, CURDATE(), '09:00:00', '13:00:00', '12:00:00', '11:00:00')");
CALL sp_expect_error('E11 only one schedule per doctor per date',
    "INSERT INTO doctor_schedules (doctor_id, available_date, start_time, end_time) VALUES (1, CURDATE(), '09:00:00', '12:00:00')");

-- APPOINTMENTS
CALL sp_expect_error('E12 two bookings cannot take the same slot',
    "INSERT INTO appointments (patient_id, schedule_id, appointment_time, booking_type) VALUES (7, 1, '09:00:00', 'ONLINE')");
CALL sp_expect_error('E13 appointment needs an existing patient (foreign key)',
    "INSERT INTO appointments (patient_id, schedule_id, appointment_time, booking_type) VALUES (999, 1, '10:00:00', 'ONLINE')");
CALL sp_expect_error('E14 booking_type must be ONLINE or WALK_IN',
    "INSERT INTO appointments (patient_id, schedule_id, appointment_time, booking_type) VALUES (7, 1, '10:00:00', 'PHONE')");
CALL sp_expect_error('E15 a WALK_IN must not have an appointment time',
    "INSERT INTO appointments (patient_id, schedule_id, appointment_time, booking_type) VALUES (7, 1, '10:00:00', 'WALK_IN')");
CALL sp_expect_error('E16 an ONLINE booking must have an appointment time',
    "INSERT INTO appointments (patient_id, schedule_id, appointment_time, booking_type) VALUES (7, 1, NULL, 'ONLINE')");

-- DELETE POLICY (RESTRICT): parents with children cannot be deleted
CALL sp_expect_error('E17 cannot delete a doctor who has schedules',
    "DELETE FROM doctors WHERE doctor_id = 1");
CALL sp_expect_error('E18 cannot delete a department that has doctors',
    "DELETE FROM departments WHERE department_id = 1");
CALL sp_expect_error('E19 cannot delete a patient who has appointments',
    "DELETE FROM patients WHERE patient_id = 1");

-- ---------------------------------------------------------------------
-- 7.3  "GOOD BEHAVIOUR" TESTS - things that SHOULD be allowed
-- ---------------------------------------------------------------------
-- P01: a CANCELLED booking releases its slot, so another patient can take it
UPDATE appointments
   SET appointment_status = 'CANCELLED', cancelled_at = NOW(),
       cancel_reason = 'Patient requested cancellation'
 WHERE appointment_id = 6;                                   -- Nisha frees CAR1 09:45
INSERT INTO appointments (patient_id, schedule_id, appointment_time, booking_type)
VALUES (7, 1, '09:45:00', 'ONLINE');                         -- Vishnu takes it
SET @appt_vishnu = LAST_INSERT_ID();   -- remember its id (failed INSERTs also use up ids, so never guess ids)
CALL sp_assert('P01 cancelled booking has active_slot NULL',
    (SELECT active_slot IS NULL FROM appointments WHERE appointment_id = 6));
CALL sp_assert('P02 the freed 09:45 slot could be booked again',
    (SELECT COUNT(*) FROM appointments WHERE schedule_id = 1 AND appointment_time = '09:45:00') = 2);

-- P03: walk-ins have NO time, so several walk-ins on one schedule are fine
INSERT INTO appointments (patient_id, schedule_id, appointment_time, booking_type)
VALUES (3, 6, NULL, 'WALK_IN'), (4, 6, NULL, 'WALK_IN');
CALL sp_assert('P03 two walk-ins (NULL time) can share one schedule',
    (SELECT COUNT(*) FROM appointments WHERE schedule_id = 6 AND booking_type = 'WALK_IN') = 2);
DELETE FROM appointments WHERE schedule_id = 6 AND booking_type = 'WALK_IN';   -- clean up

-- P04: ON DELETE SET NULL - deleting an appointment keeps the notification
INSERT INTO appointments (patient_id, schedule_id, appointment_time, booking_type)
VALUES (8, 3, '10:00:00', 'ONLINE');
SET @tmp_appt = LAST_INSERT_ID();
INSERT INTO notifications (patient_id, appointment_id, message, notification_type)
VALUES (8, @tmp_appt, 'Temporary booking message', 'BOOKED');
DELETE FROM appointments WHERE appointment_id = @tmp_appt;
CALL sp_assert('P04 notification survives; its appointment_id became NULL',
    (SELECT COUNT(*) FROM notifications
      WHERE message = 'Temporary booking message' AND appointment_id IS NULL) = 1);
DELETE FROM notifications WHERE message = 'Temporary booking message';          -- clean up


-- ---------------------------------------------------------------------
-- 7.4  WORKFLOW TEST A - check-in and tokens (design doc 1.9)
--      Story: three online patients and one walk-in arrive for CAR1.
-- ---------------------------------------------------------------------
SET @app_user_id = 2;       -- "logged-in user" = receptionist Anitha (used by the audit trigger)

CALL sp_check_in(1, 2, 0, NULL, @tok1, @txt1);
CALL sp_check_in(2, 2, 0, NULL, @tok2, @txt2);
CALL sp_check_in(3, 2, 0, NULL, @tok3, @txt3);

CALL sp_assert('W01 first check-in gets token CAR1-001',  @txt1 = 'CAR1-001');
CALL sp_assert('W02 numbers are consecutive: CAR1-002, CAR1-003', @txt2 = 'CAR1-002' AND @txt3 = 'CAR1-003');
CALL sp_assert('W03 the queue was created automatically at first check-in (exactly 1)',
    (SELECT COUNT(*) FROM queues WHERE doctor_id = 1 AND queue_date = CURDATE()) = 1);
CALL sp_assert('W04 appointments 1-3 are now CHECKED_IN',
    (SELECT COUNT(*) FROM appointments WHERE appointment_id IN (1,2,3) AND appointment_status = 'CHECKED_IN') = 3);
CALL sp_assert('W05 queue counter last_token_number = 3',
    (SELECT last_token_number FROM queues WHERE doctor_id = 1 AND queue_date = CURDATE()) = 3);

-- Walk-in: appointment + token in one transaction
CALL sp_register_walk_in(8, 1, 2, 0, NULL, @walkin_appt, @tok4, @txt4);
CALL sp_assert('W06 walk-in gets token CAR1-004', @txt4 = 'CAR1-004');
CALL sp_assert('W07 walk-in appointment is WALK_IN, CHECKED_IN, no time',
    (SELECT booking_type = 'WALK_IN' AND appointment_status = 'CHECKED_IN' AND appointment_time IS NULL
       FROM appointments WHERE appointment_id = @walkin_appt));

-- Things that must be refused
CALL sp_expect_error('W08 cannot check in the same appointment twice',
    "CALL sp_check_in(1, 2, 0, NULL, @x1, @x2)");
CALL sp_expect_error('W09 cannot check in an appointment that does not exist',
    "CALL sp_check_in(9999, 2, 0, NULL, @x1, @x2)");
CALL sp_expect_error('W10 cannot check in for TOMORROW (appointment 5)',
    "CALL sp_check_in(5, 2, 0, NULL, @x1, @x2)");
CALL sp_assert('W11 transaction rolled back: appointment 5 is still BOOKED with no token',
    (SELECT appointment_status FROM appointments WHERE appointment_id = 5) = 'BOOKED'
    AND (SELECT COUNT(*) FROM queue_tokens WHERE appointment_id = 5) = 0);
CALL sp_expect_error('W12 walk-in refused when the doctor is ON_LEAVE (ORT1)',
    "CALL sp_register_walk_in(8, 4, 2, 0, NULL, @x1, @x2, @x3)");
CALL sp_assert('W13 failed walk-in left no appointment behind',
    (SELECT COUNT(*) FROM appointments WHERE schedule_id = 4) = 0);
CALL sp_expect_error('W14 walk-in refused when the doctor has no schedule today (PED1)',
    "CALL sp_register_walk_in(8, 5, 2, 0, NULL, @x1, @x2, @x3)");


-- ---------------------------------------------------------------------
-- 7.5  WORKFLOW TEST B - emergency priority and queue order
-- ---------------------------------------------------------------------
CALL sp_assert('B01 before emergency: CAR1-001 is position 1 and CAR1-003 is position 3',
    (SELECT queue_position FROM v_todays_queue WHERE token_text = 'CAR1-001') = 1
    AND (SELECT queue_position FROM v_todays_queue WHERE token_text = 'CAR1-003') = 3);

CALL sp_expect_error('B02 emergency priority without a reason is refused',
    "UPDATE queue_tokens SET priority = 1 WHERE appointment_id = 3");
CALL sp_expect_error('B03 priority value must be 0 or 1',
    "UPDATE queue_tokens SET priority = 2, priority_reason = 'x' WHERE appointment_id = 3");

UPDATE queue_tokens
   SET priority = 1, priority_reason = 'Severe chest pain - emergency'
 WHERE appointment_id = 3;

CALL sp_assert('B04 after emergency: CAR1-003 jumps to position 1, CAR1-001 moves to 2',
    (SELECT queue_position FROM v_todays_queue WHERE token_text = 'CAR1-003') = 1
    AND (SELECT queue_position FROM v_todays_queue WHERE token_text = 'CAR1-001') = 2);
CALL sp_assert('B05 estimated wait of the next patient (CAR1-001) = 1 x 15 minutes',
    (SELECT est_wait_minutes FROM v_todays_queue WHERE token_text = 'CAR1-001') = 15);
CALL sp_assert('B06 priority change was audited with old/new value and reason',
    (SELECT COUNT(*) FROM audit_logs
      WHERE action = 'PRIORITY_CHANGE' AND old_value = '0' AND new_value = '1'
        AND description = 'Severe chest pain - emergency' AND user_id = 2) = 1);


-- ---------------------------------------------------------------------
-- 7.6  WORKFLOW TEST C - the doctor works through the queue
-- ---------------------------------------------------------------------
SET @app_user_id = 4;       -- now the "logged-in user" is Dr. Menon

-- Call next (CAR1-003, the emergency patient)
UPDATE queue_tokens SET token_status = 'CALLED' WHERE appointment_id = 3;
CALL sp_assert('C01 token becomes CALLED and called_time is filled automatically',
    (SELECT token_status = 'CALLED' AND called_time IS NOT NULL FROM queue_tokens WHERE appointment_id = 3));

CALL sp_expect_error('C02 doctor cannot call a second patient while one is CALLED',
    "UPDATE queue_tokens SET token_status = 'CALLED' WHERE appointment_id = 1");
CALL sp_expect_error('C03 invalid jump WAITING -> COMPLETED is refused',
    "UPDATE queue_tokens SET token_status = 'COMPLETED' WHERE appointment_id = 1");

-- Start consultation
UPDATE queue_tokens SET token_status = 'IN_PROGRESS' WHERE appointment_id = 3;
INSERT INTO consultations (token_id, start_time)
SELECT token_id, NOW() - INTERVAL 12 MINUTE      -- pretend it started 12 minutes ago
  FROM queue_tokens WHERE appointment_id = 3;

CALL sp_expect_error('C04 IN_PROGRESS cannot be cancelled (only completed)',
    "UPDATE queue_tokens SET token_status = 'CANCELLED' WHERE appointment_id = 3");

-- Complete consultation
UPDATE consultations SET end_time = NOW(), consultation_notes = 'ECG normal. Follow-up in 2 weeks.'
 WHERE token_id = (SELECT token_id FROM queue_tokens WHERE appointment_id = 3);
UPDATE queue_tokens SET token_status = 'COMPLETED' WHERE appointment_id = 3;

CALL sp_assert('C05 trigger copied COMPLETED to the appointment',
    (SELECT appointment_status FROM appointments WHERE appointment_id = 3) = 'COMPLETED');
CALL sp_expect_error('C06 a COMPLETED token cannot go back to WAITING (final state)',
    "UPDATE queue_tokens SET token_status = 'WAITING' WHERE appointment_id = 3");
CALL sp_expect_error('C07 a COMPLETED appointment cannot go back to BOOKED (final state)',
    "UPDATE appointments SET appointment_status = 'BOOKED' WHERE appointment_id = 3");

-- Skip and recall: patient 1 is not in the room when called
UPDATE queue_tokens SET token_status = 'SKIPPED' WHERE appointment_id = 1;
CALL sp_assert('C08 SKIPPED token is not counted in the waiting positions',
    (SELECT queue_position FROM v_todays_queue WHERE token_text = 'CAR1-001') IS NULL);

-- Call the next waiting patient (CAR1-002) and finish the consultation
UPDATE queue_tokens SET token_status = 'CALLED' WHERE appointment_id = 2;
CALL sp_expect_error('C09 cannot RECALL the skipped patient while another is CALLED',
    "UPDATE queue_tokens SET token_status = 'CALLED' WHERE appointment_id = 1");
UPDATE queue_tokens SET token_status = 'IN_PROGRESS' WHERE appointment_id = 2;
INSERT INTO consultations (token_id, start_time)
SELECT token_id, NOW() - INTERVAL 8 MINUTE FROM queue_tokens WHERE appointment_id = 2;
UPDATE consultations SET end_time = NOW()
 WHERE token_id = (SELECT token_id FROM queue_tokens WHERE appointment_id = 2);
UPDATE queue_tokens SET token_status = 'COMPLETED' WHERE appointment_id = 2;

-- Now recall the skipped patient; they still do not show up -> NO_SHOW
UPDATE queue_tokens SET token_status = 'CALLED' WHERE appointment_id = 1;
CALL sp_assert('C10 recall works: SKIPPED -> CALLED', 
    (SELECT token_status FROM queue_tokens WHERE appointment_id = 1) = 'CALLED');
UPDATE queue_tokens SET token_status = 'NO_SHOW' WHERE appointment_id = 1;
CALL sp_assert('C11 NO_SHOW token marks its appointment NO_SHOW',
    (SELECT appointment_status FROM appointments WHERE appointment_id = 1) = 'NO_SHOW');

-- Cancel the walk-in while waiting
UPDATE queue_tokens SET token_status = 'CANCELLED' WHERE appointment_id = @walkin_appt;
CALL sp_assert('C12 CANCELLED token cancels the appointment and sets cancelled_at',
    (SELECT appointment_status = 'CANCELLED' AND cancelled_at IS NOT NULL
       FROM appointments WHERE appointment_id = @walkin_appt));

CALL sp_assert('C13 token status changes were audited by user 4 (doctor)',
    (SELECT COUNT(*) FROM audit_logs WHERE action = 'TOKEN_STATUS' AND user_id = 4) >= 8);


-- ---------------------------------------------------------------------
-- 7.7  WORKFLOW TEST D - queue states OPEN / PAUSED / CLOSED (CAR2)
-- ---------------------------------------------------------------------
SET @app_user_id = 2;

INSERT INTO appointments (patient_id, schedule_id, appointment_time, booking_type) VALUES (4, 2, '09:00:00', 'ONLINE');
SET @q_a1 = LAST_INSERT_ID();
INSERT INTO appointments (patient_id, schedule_id, appointment_time, booking_type) VALUES (5, 2, '09:10:00', 'ONLINE');
SET @q_a2 = LAST_INSERT_ID();
INSERT INTO appointments (patient_id, schedule_id, appointment_time, booking_type) VALUES (6, 2, '09:20:00', 'ONLINE');
SET @q_a3 = LAST_INSERT_ID();

CALL sp_check_in(@q_a1, 2, 0, NULL, @tq1, @txtq1);
CALL sp_assert('D01 CAR2 has its own numbering: CAR2-001', @txtq1 = 'CAR2-001');

-- PAUSED: check-in allowed, calling blocked
UPDATE queues SET status = 'PAUSED' WHERE doctor_id = 2 AND queue_date = CURDATE();
CALL sp_check_in(@q_a2, 2, 0, NULL, @tq2, @txtq2);
CALL sp_assert('D02 PAUSED queue still allows check-in (CAR2-002)', @txtq2 = 'CAR2-002');
CALL sp_expect_error('D03 PAUSED queue blocks calling',
    "UPDATE queue_tokens SET token_status = 'CALLED' WHERE appointment_id = @q_a1");

-- Reopen: calling works again
UPDATE queues SET status = 'OPEN' WHERE doctor_id = 2 AND queue_date = CURDATE();
UPDATE queue_tokens SET token_status = 'CALLED' WHERE appointment_id = @q_a1;
CALL sp_assert('D04 reopened queue allows calling',
    (SELECT token_status FROM queue_tokens WHERE appointment_id = @q_a1) = 'CALLED');

-- CLOSED: check-in blocked
UPDATE queues SET status = 'CLOSED' WHERE doctor_id = 2 AND queue_date = CURDATE();
CALL sp_expect_error('D05 CLOSED queue blocks check-in',
    "CALL sp_check_in(@q_a3, 2, 0, NULL, @x1, @x2)");
CALL sp_assert('D06 refused check-in rolled back: still BOOKED, no token',
    (SELECT appointment_status FROM appointments WHERE appointment_id = @q_a3) = 'BOOKED'
    AND (SELECT COUNT(*) FROM queue_tokens WHERE appointment_id = @q_a3) = 0);


-- ---------------------------------------------------------------------
-- 7.8  QUEUE / TOKEN / CONSULTATION CONSTRAINT TESTS
-- ---------------------------------------------------------------------
CALL sp_expect_error('Q01 only one queue per doctor per date',
    "INSERT INTO queues (doctor_id, queue_date) VALUES (1, CURDATE())");
CALL sp_expect_error('Q02 an appointment can have only one token',
    "INSERT INTO queue_tokens (queue_id, appointment_id, token_number, check_in_time)
     VALUES ((SELECT queue_id FROM queues WHERE doctor_id = 1 AND queue_date = CURDATE()), 1, 99, NOW())");
CALL sp_expect_error('Q03 token_number must be unique inside a queue',
    "INSERT INTO queue_tokens (queue_id, appointment_id, token_number, check_in_time)
     VALUES ((SELECT queue_id FROM queues WHERE doctor_id = 1 AND queue_date = CURDATE()), @appt_vishnu, 1, NOW())");
CALL sp_expect_error('Q04 token needs an existing queue (foreign key)',
    "INSERT INTO queue_tokens (queue_id, appointment_id, token_number, check_in_time) VALUES (9999, @appt_vishnu, 50, NOW())");
CALL sp_expect_error('Q05 consultation end_time cannot be before start_time',
    "INSERT INTO consultations (token_id, start_time, end_time)
     VALUES ((SELECT token_id FROM queue_tokens WHERE appointment_id = 1), NOW(), NOW() - INTERVAL 1 HOUR)");
CALL sp_expect_error('Q06 a token can have only one consultation',
    "INSERT INTO consultations (token_id, start_time)
     SELECT token_id, NOW() FROM queue_tokens WHERE appointment_id = 3");
CALL sp_expect_error('Q07 cannot delete a queue that has tokens',
    "DELETE FROM queues WHERE doctor_id = 1 AND queue_date = CURDATE()");


-- ---------------------------------------------------------------------
-- 7.9  VIEW AND AUDIT TESTS
-- ---------------------------------------------------------------------
CALL sp_assert('V01 v_todays_queue returns rows',
    (SELECT COUNT(*) FROM v_todays_queue) > 0);
CALL sp_assert('V02 v_appointment_details has one row per appointment',
    (SELECT COUNT(*) FROM v_appointment_details) = (SELECT COUNT(*) FROM appointments));
CALL sp_assert('V03 v_appointment_details shows the token text of appointment 3',
    (SELECT token_text FROM v_appointment_details WHERE appointment_id = 3) = 'CAR1-003');
CALL sp_assert('V04 v_daily_summary (today): 2 completed, 1 no-show',
    (SELECT completed = 2 AND no_shows = 1 FROM v_daily_summary WHERE visit_date = CURDATE()));
CALL sp_assert('V05 v_doctor_stats: CAR1 has 2 completed and an average consultation time',
    (SELECT completed = 2 AND avg_consultation_minutes IS NOT NULL
       FROM v_doctor_stats WHERE doctor_code = 'CAR1'));
CALL sp_assert('V06 v_waiting_times has a row for CAR1 today',
    (SELECT COUNT(*) FROM v_waiting_times WHERE doctor_code = 'CAR1' AND queue_date = CURDATE()) = 1);
CALL sp_assert('V07 audit log has exactly 6 CHECK_IN rows (the refused check-ins left none)',
    (SELECT COUNT(*) FROM audit_logs WHERE action = 'CHECK_IN') = 6);


-- ---------------------------------------------------------------------
-- 7.10  SECURITY TESTS (authentication + authorization)
--       (The script runs as the MySQL admin, so here we inspect the
--        permission tables and test the safe procedures. Part 8 shows
--        how to log in AS each account and try to break the rules.)
-- ---------------------------------------------------------------------
CALL sp_assert('S01 the 5 roles exist',
    (SELECT COUNT(*) FROM mysql.user
      WHERE user IN ('role_admin','role_receptionist','role_doctor','role_patient','role_auth')) = 5);
CALL sp_assert('S02 the 5 application accounts exist and each has a default role',
    (SELECT COUNT(*) FROM mysql.default_roles
      WHERE user IN ('app_admin','app_reception','app_doctor','app_patient','app_auth')) = 5);
CALL sp_assert('S03 NO role has the DELETE privilege (records are deactivated, never deleted)',
    (SELECT COUNT(*) FROM mysql.tables_priv
      WHERE db = 'hospital_queue_db' AND user LIKE 'role\\_%'
        AND FIND_IN_SET('Delete', table_priv) > 0) = 0);
CALL sp_assert('S04 role_patient has no privilege on any base table (views only)',
    (SELECT COUNT(*) FROM mysql.tables_priv
      WHERE db = 'hospital_queue_db' AND user = 'role_patient' AND table_name NOT LIKE 'v\\_%') = 0
    AND (SELECT COUNT(*) FROM mysql.columns_priv
      WHERE db = 'hospital_queue_db' AND user = 'role_patient') = 0);
CALL sp_assert('S05 no role can SELECT users.password_hash',
    (SELECT COUNT(*) FROM mysql.tables_priv
      WHERE db = 'hospital_queue_db' AND table_name = 'users' AND user LIKE 'role\\_%'
        AND FIND_IN_SET('Select', table_priv) > 0) = 0
    AND (SELECT COUNT(*) FROM mysql.columns_priv
      WHERE db = 'hospital_queue_db' AND table_name = 'users' AND column_name = 'password_hash'
        AND user LIKE 'role\\_%' AND FIND_IN_SET('Select', column_priv) > 0) = 0);
CALL sp_assert('S06 only role_admin can write the users table',
    (SELECT COUNT(DISTINCT user) FROM mysql.tables_priv
      WHERE db = 'hospital_queue_db' AND table_name = 'users' AND user LIKE 'role\\_%'
        AND (FIND_IN_SET('Insert', table_priv) > 0 OR FIND_IN_SET('Update', table_priv) > 0)) = 1
    AND (SELECT COUNT(DISTINCT user) FROM mysql.columns_priv
      WHERE db = 'hospital_queue_db' AND table_name = 'users'
        AND user LIKE 'role\\_%' AND FIND_IN_SET('Update', column_priv) > 0) = 1);
CALL sp_assert('S08 only role_auth may call sp_get_login (no logged-in role can fetch password hashes)',
    (SELECT COUNT(*) FROM mysql.procs_priv
      WHERE db = 'hospital_queue_db' AND routine_name = 'sp_get_login' AND user LIKE 'role\\_%') = 1
    AND (SELECT COUNT(*) FROM mysql.procs_priv
      WHERE db = 'hospital_queue_db' AND routine_name = 'sp_get_login' AND user = 'role_auth') = 1);
CALL sp_assert('S09 role_auth has no table or view privileges at all',
    (SELECT COUNT(*) FROM mysql.tables_priv WHERE db = 'hospital_queue_db' AND user = 'role_auth') = 0
    AND (SELECT COUNT(*) FROM mysql.columns_priv WHERE db = 'hospital_queue_db' AND user = 'role_auth') = 0);
CALL sp_assert('S07 consultation notes are not readable by admin or receptionist',
    (SELECT COUNT(*) FROM mysql.columns_priv
      WHERE db = 'hospital_queue_db' AND table_name = 'consultations'
        AND column_name = 'consultation_notes' AND user IN ('role_admin','role_receptionist')) = 0);

-- Patient self-registration
CALL sp_register_patient_account('pat_new', 'DUMMY_HASH_replace_with_bcrypt', 'New Patient',
                                 '2000-01-01', 'FEMALE', '9876500099', 'new@example.com',
                                 @new_uid, @new_pid);
CALL sp_assert('R01 registration creates a user with role PATIENT linked to a patient profile',
    (SELECT role FROM users WHERE user_id = @new_uid) = 'PATIENT'
    AND (SELECT user_id FROM patients WHERE patient_id = @new_pid) = @new_uid);
CALL sp_expect_error('R02 registering an existing username is refused',
    "CALL sp_register_patient_account('pat_new','x','Duplicate Person',NULL,NULL,NULL,NULL,@u1,@p1)");
CALL sp_assert('R03 the failed registration left nothing behind (rolled back)',
    (SELECT COUNT(*) FROM patients WHERE full_name = 'Duplicate Person') = 0);

-- Booking (tomorrow, CAR1: 09:00-13:00, break 11:00-11:15, 15-minute slots; Joby holds 09:00)
CALL sp_book_appointment(2, 5, '09:15:00', @bk1);
CALL sp_assert('R04 patient 2 booked CAR1 tomorrow 09:15 (BOOKED, ONLINE) and got a notification',
    (SELECT appointment_status = 'BOOKED' AND booking_type = 'ONLINE' FROM appointments WHERE appointment_id = @bk1)
    AND (SELECT COUNT(*) FROM notifications
          WHERE patient_id = 2 AND appointment_id = @bk1 AND notification_type = 'BOOKED') = 1);
CALL sp_expect_error('R05 booking a slot that is already taken is refused',
    "CALL sp_book_appointment(7, 5, '09:15:00', @x1)");
CALL sp_expect_error('R06 booking inside the doctor break is refused',
    "CALL sp_book_appointment(7, 5, '11:00:00', @x1)");
CALL sp_expect_error('R07 booking a time that is not on the 15-minute slot grid is refused',
    "CALL sp_book_appointment(7, 5, '09:10:00', @x1)");
CALL sp_expect_error('R08 booking after working hours is refused',
    "CALL sp_book_appointment(7, 5, '13:00:00', @x1)");
CALL sp_expect_error('R09 booking a doctor who is ON_LEAVE is refused',
    "CALL sp_book_appointment(7, 4, '10:00:00', @x1)");
CALL sp_expect_error('R10 a patient cannot hold two active bookings with the same doctor on one date',
    "CALL sp_book_appointment(2, 5, '09:30:00', @x1)");

-- Cancelling: ownership and status rules
CALL sp_expect_error('R11 patient 7 cannot cancel patient 2''s appointment',
    "CALL sp_cancel_my_appointment(7, @bk1, 'not mine')");
CALL sp_assert('R12 that attempt changed nothing: appointment is still BOOKED',
    (SELECT appointment_status FROM appointments WHERE appointment_id = @bk1) = 'BOOKED');
CALL sp_expect_error('R13 cancellation needs a reason',
    "CALL sp_cancel_my_appointment(2, @bk1, '   ')");
CALL sp_expect_error('R14 a COMPLETED appointment cannot be cancelled online',
    "CALL sp_cancel_my_appointment(3, 3, 'too late')");
CALL sp_cancel_my_appointment(2, @bk1, 'Cannot attend');
CALL sp_assert('R15 own appointment cancelled: status, reason, freed slot, notification, audit row',
    (SELECT appointment_status = 'CANCELLED' AND cancel_reason = 'Cannot attend' AND active_slot IS NULL
       FROM appointments WHERE appointment_id = @bk1)
    AND (SELECT COUNT(*) FROM notifications
          WHERE appointment_id = @bk1 AND notification_type = 'CANCELLED') = 1
    AND (SELECT COUNT(*) FROM audit_logs
          WHERE action = 'CANCEL_APPOINTMENT' AND record_id = @bk1) = 1);
CALL sp_book_appointment(7, 5, '09:15:00', @bk2);
CALL sp_assert('R16 the freed slot can be booked by another patient',
    (SELECT appointment_status FROM appointments WHERE appointment_id = @bk2) = 'BOOKED');

-- The three security views expose no private columns
CALL sp_assert('R17 v_booked_slots shows times only (2 columns, no patient data)',
    (SELECT COUNT(*) FROM information_schema.columns
      WHERE table_schema = DATABASE() AND table_name = 'v_booked_slots') = 2);
CALL sp_assert('R18 v_doctor_list shows only active doctors (6 of 6 in the sample data)',
    (SELECT COUNT(*) FROM v_doctor_list) = 6);


-- ---------------------------------------------------------------------
-- 7.11  TEST REPORT
-- ---------------------------------------------------------------------
SELECT result, COUNT(*) AS number_of_tests
  FROM test_results
 GROUP BY result;

-- All tests in order (look at the 'detail' column to see WHY each was rejected)
SELECT test_no, test_name, result, detail
  FROM test_results
 ORDER BY test_no;

-- Only the failures (this should return ZERO rows)
SELECT test_no, test_name, detail
  FROM test_results
 WHERE result = 'FAIL';


/* =====================================================================
   PART 8 - TRY IT YOURSELF
   Run these one at a time and read the results. Change the values and
   see what happens.
   ===================================================================== */

-- Today's queue for every doctor (waiting patients first, in calling order)
SELECT doctor_code, token_text, patient_name, token_status, priority,
       queue_position, est_wait_minutes
  FROM v_todays_queue
 ORDER BY doctor_code, token_status <> 'WAITING', queue_position, token_text;

-- Every appointment with doctor, department and token
SELECT * FROM v_appointment_details ORDER BY appointment_date, doctor_name, appointment_time;

-- Dashboard numbers
SELECT * FROM v_daily_summary;
SELECT * FROM v_doctor_stats;
SELECT * FROM v_waiting_times;

-- Audit history (who did what, old value -> new value)
SELECT log_id, user_id, action, record_id, old_value, new_value, description, action_time
  FROM audit_logs
 ORDER BY log_id;

-- Peek at the generated column: cancelled and walk-in rows show NULL
SELECT appointment_id, appointment_time, booking_type, appointment_status, active_slot
  FROM appointments;

-- Learn how MySQL uses an index (look at the "key" column of the result)
EXPLAIN SELECT * FROM patients WHERE phone = '9876500003';

-- ---------------------------------------------------------------------
-- SECURITY DEMO: log in AS each application account and try to break the
-- rules. Run these in a terminal (they use the placeholder passwords):
--
--   mysql -u app_auth -p hospital_queue_db          (password: Change_Me_Auth#1)
--     SELECT * FROM users;                       -> ERROR: denied (no table access)
--     CALL sp_get_login('admin');                -> works (Python checks the hash)
--
--   mysql -u app_patient -p hospital_queue_db       (password: Change_Me_Patient#1)
--     SELECT * FROM users;                       -> ERROR: SELECT command denied
--     SELECT * FROM patients;                    -> ERROR: SELECT command denied
--     DELETE FROM appointments;                  -> ERROR: DELETE command denied
--     CALL sp_my_appointments(1);                -> works: only patient 1's rows
--     CALL sp_get_login('admin');                -> ERROR: execute denied (cannot fetch hashes)
--
--   mysql -u app_doctor -p hospital_queue_db        (password: Change_Me_Doctor#1)
--     SELECT * FROM users;                       -> ERROR: denied
--     SELECT phone FROM patients;                -> ERROR: only 4 columns allowed
--     SELECT * FROM v_todays_queue;              -> works
--     UPDATE queue_tokens SET check_in_time = NOW();  -> ERROR: only status/priority columns
--
--   mysql -u app_reception -p hospital_queue_db     (password: Change_Me_Reception#1)
--     SELECT * FROM audit_logs;                  -> ERROR: denied
--     CALL sp_check_in(...);                     -> works
--
--   mysql -u app_admin -p hospital_queue_db         (password: Change_Me_Admin#1)
--     SELECT password_hash FROM users;           -> ERROR: denied
--     SELECT username, role FROM users;          -> works
--     DELETE FROM doctors;                       -> ERROR: nobody can delete
-- ---------------------------------------------------------------------

-- Which privileges does each role have?
SHOW GRANTS FOR 'role_patient';
SHOW GRANTS FOR 'app_patient'@'localhost' USING 'role_patient';

-- ===== END OF FILE =====
