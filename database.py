# ---------------------------------------------------------------
# database.py  -  ALL the MySQL code lives here.
#
# In class you wrote this every time:
#
#     mydb = mysql.connector.connect(host=..., user=..., password=...)
#     mycursor = mydb.cursor()
#     mycursor.execute(sql, values)
#     mydb.commit()
#
# Here the same steps are written ONCE inside small functions, so the
# rest of the project can just say:  get_rows("SELECT ...")
# ---------------------------------------------------------------
from datetime import timedelta
from decimal import Decimal

import mysql.connector

import config


def connect():
    """Open a connection to MySQL (same as the connect() from class)."""
    connection = mysql.connector.connect(
        host=config.HOST,
        user=config.USER,
        port=config.PORT,
        password=config.PASSWORD,
        database=config.DATABASE,
    )
    cursor = connection.cursor()
    cursor.execute("SET time_zone = '+05:30'")      # India time, as in the design document
    cursor.close()
    return connection


def tidy(value):
    """MySQL gives TIME as a timedelta and SUM() as a Decimal. Make them simple."""
    if isinstance(value, timedelta):                 # 09:15:00  ->  "09:15"
        seconds = int(value.total_seconds())
        return f"{seconds // 3600:02d}:{seconds % 3600 // 60:02d}"
    if isinstance(value, Decimal):
        return int(value) if value == int(value) else float(value)
    return value


# ---------------------------------------------------------------
# 1) SELECT  -> get_rows() and get_one()
# ---------------------------------------------------------------
def get_rows(sql, values=()):
    """Run a SELECT. Returns a list of rows; each row is a dictionary:
           {"patient_id": 1, "full_name": "Meera Das", ...}"""
    connection = connect()
    try:
        cursor = connection.cursor(dictionary=True)      # dictionary=True -> rows with column names
        cursor.execute(sql, values)
        rows = cursor.fetchall()
        cursor.close()
    finally:
        connection.close()                               # always close, even if there was an error
    return [{name: tidy(value) for name, value in row.items()} for row in rows]


def get_one(sql, values=()):
    """Run a SELECT and return only the first row (or None if there is none)."""
    rows = get_rows(sql, values)
    if len(rows) > 0:
        return rows[0]
    return None


# ---------------------------------------------------------------
# 2) INSERT / UPDATE  -> run_command()
# ---------------------------------------------------------------
def run_command(sql, values=(), user_id=None):
    """Run ONE INSERT / UPDATE, then commit (like mydb.commit() in class).
    Returns the id of the new row for an INSERT.

    user_id = who is doing this. The database audit trigger writes it to the
    audit log (it reads the MySQL variable @app_user_id)."""
    connection = connect()
    try:
        cursor = connection.cursor()
        if user_id is not None:
            cursor.execute("SET @app_user_id = %s", (user_id,))
        cursor.execute(sql, values)
        connection.commit()
        new_id = cursor.lastrowid
        cursor.close()
    finally:
        connection.close()
    return new_id


# ---------------------------------------------------------------
# 3) SEVERAL changes that must succeed TOGETHER  -> run_transaction()
# ---------------------------------------------------------------
def run_transaction(steps, user_id=None):
    """steps = a list of (sql, values).
    Either ALL of them are saved, or NONE (if one fails everything is undone).
    Returns the list of new ids."""
    connection = connect()
    new_ids = []
    try:
        cursor = connection.cursor()
        if user_id is not None:
            cursor.execute("SET @app_user_id = %s", (user_id,))
        for sql, values in steps:
            cursor.execute(sql, values)
            new_ids.append(cursor.lastrowid)
        connection.commit()                  # save everything
        cursor.close()
    except Exception:
        connection.rollback()                # undo everything
        raise
    finally:
        connection.close()
    return new_ids


# ---------------------------------------------------------------
# 4) Stored procedures that give back values  -> call_procedure()
# ---------------------------------------------------------------
def call_procedure(call_sql, values, output_names, user_id=None):
    """The database has ready-made procedures, e.g. sp_check_in.
    Some of them give back results in 'output variables' (@token_text).

        call_procedure("CALL sp_check_in(%s,%s,%s,%s,@token_id,@token_text)",
                       (appointment_id, user_id, 0, None),
                       ["@token_id", "@token_text"], user_id)
        ->  [12, "CAR1-004"]
    """
    connection = connect()
    try:
        cursor = connection.cursor()
        if user_id is not None:
            cursor.execute("SET @app_user_id = %s", (user_id,))
        cursor.execute(call_sql, values)                          # 1. run the procedure
        cursor.execute("SELECT " + ", ".join(output_names))       # 2. read its output variables
        results = list(cursor.fetchone())
        cursor.close()
    finally:
        connection.close()
    return results


# ---------------------------------------------------------------
# Turn an error into a message that is OK to show on the screen
# ---------------------------------------------------------------
def error_message(error):
    if isinstance(error, mysql.connector.Error):
        if error.errno == 1644:      # a message written by OUR triggers/procedures in the SQL file
            return error.msg
        if error.errno == 1062:
            return "That value already exists, or that time slot is already booked."
        if error.errno in (1451, 1452):
            return "A related record is missing or still in use."
        if error.errno == 3819:
            return "The data breaks a database rule."
        if error.errno in (1048, 1265, 1292, 1366):
            return "One of the values is missing or not valid."
        if error.errno in (1045, 1049, 2002, 2003):
            return "Cannot connect to MySQL. Is it running? Are the details in config.py correct?"
        return "Database error: " + str(error.msg)
    return str(error)                # our own ValueError messages are already friendly
