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

