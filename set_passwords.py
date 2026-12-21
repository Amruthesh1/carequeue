# ---------------------------------------------------------------
# set_passwords.py  -  run ONCE after loading hospital_queue_db.sql
#
# The sample users in the SQL file have a dummy password hash, so nobody can
# log in yet. This gives every such user a real bcrypt hash of the demo
# password below.      Run:   python set_passwords.py
# ---------------------------------------------------------------
from accounts import hash_password
from database import get_rows, run_command

DEMO_PASSWORD = "Demo@1234"          # change it if you like (8+ characters, letter + digit)

users = get_rows("SELECT user_id, username FROM users WHERE password_hash LIKE 'DUMMY%'")
hashed = hash_password(DEMO_PASSWORD)
for user in users:
    run_command("UPDATE users SET password_hash = %s WHERE user_id = %s", (hashed, user["user_id"]), 1)
    print("password set for", user["username"])
print(f"\nDone. Log in with any of these users and the password {DEMO_PASSWORD}")
