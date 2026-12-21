# ---------------------------------------------------------------
# accounts.py  -  login, password hashing and patient registration
#
# A password is NEVER saved as plain text. We save a "hash": a scrambled
# version that cannot be turned back into the password. bcrypt makes it:
#     hash = bcrypt.hashpw(password, salt)       (when saving)
#     bcrypt.checkpw(password, hash)             (when logging in)
# ---------------------------------------------------------------
import re

import bcrypt

from database import call_procedure, get_one


def check_password_rules(password):
    if len(password) < 8:
        raise ValueError("Password must have at least 8 characters.")
    if len(password.encode()) > 72:
        raise ValueError("Password is too long (maximum 72 bytes).")
    if not re.search("[A-Za-z]", password) or not re.search("[0-9]", password):
        raise ValueError("Password must contain at least one letter and one digit.")


def hash_password(password):
    check_password_rules(password)
    hashed = bcrypt.hashpw(password.encode(), bcrypt.gensalt())
    return hashed.decode()


def password_matches(password, saved_hash):
    try:
        return bcrypt.checkpw(password.encode(), saved_hash.encode())
    except ValueError:                 # the sample users still have a dummy hash
        return False


def check_username(username):
    if not re.fullmatch("[A-Za-z0-9_.-]{3,50}", username):
        raise ValueError("Username: 3 to 50 characters, only letters, digits, . _ -")


def login(username, password):
    """Returns the user as a dictionary, e.g.
         {"user_id": 2, "username": "reception1", "full_name": "Anitha Nair",
          "role": "RECEPTIONIST", "patient_id": None, "doctor_id": None}
    Raises ValueError if the username or password is wrong."""
    username = username.strip()
    user = get_one("""
        SELECT u.user_id, u.username, u.password_hash, u.full_name, u.role, u.is_active,
               p.patient_id, d.doctor_id
          FROM users u
          LEFT JOIN patients p ON p.user_id = u.user_id
          LEFT JOIN doctors  d ON d.user_id = u.user_id
         WHERE u.username = %s""", (username,))

    # Same message for "no such user" and "wrong password" (do not help hackers).
    if user is None or not password_matches(password, user["password_hash"]) or not user["is_active"]:
        raise ValueError("Invalid username or password.")

    del user["password_hash"]          # never keep the hash in memory longer than needed
    return user


def register_patient_account(username, password, full_name, date_of_birth=None,
                             gender="UNKNOWN", phone=None, email=None):
    """A patient creates their own login. Returns (user_id, patient_id).
    The database procedure forces the role to PATIENT."""
    check_username(username)
    full_name = full_name.strip()
    if full_name == "":
        raise ValueError("Full name is required.")
    values = (username, hash_password(password), full_name, date_of_birth,
              gender, phone or None, email or None)
    user_id, patient_id = call_procedure(
        "CALL sp_register_patient_account(%s,%s,%s,%s,%s,%s,%s,@uid,@pid)",
        values, ["@uid", "@pid"])
    return user_id, patient_id
