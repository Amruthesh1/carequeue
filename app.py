# ---------------------------------------------------------------
# app.py  -  START HERE:   streamlit run app.py
#
# Shows the sign-in screen. After login, each role sees only its own pages.
# ---------------------------------------------------------------
import os
import time

os.environ["TZ"] = "Asia/Kolkata"           # dates and clocks follow Indian time on the server
if hasattr(time, "tzset"):                   # only exists on Linux (Streamlit Cloud), not Windows
    time.tzset()

from datetime import date

import streamlit as st

import ui
from accounts import login, register_patient_account
from database import error_message

st.set_page_config(page_title=ui.APP_NAME, page_icon=":material/local_hospital:", layout="wide")
ui.inject_css()


# ------------------------------------------------------------ sign-in screen
def sign_in_screen():
    brand, forms = st.columns([1, 1], gap="large")

    with brand:
        st.markdown(f"""
            <div class="brand">
              <div class="brand-name">{ui.APP_NAME}</div>
              <h1>Every patient seen in the right order.</h1>
              <p>Book a time online, or walk in and get a token.</p>
              <p>Emergencies move to the front of the line.</p>
              <p>Patients and staff see the same live queue and waiting time.</p>
            </div>""", unsafe_allow_html=True)

    with forms:
        st.write("")
        ui.show_flash()
        tab_in, tab_new = st.tabs(["Sign in", "Create patient account"])

        with tab_in:
            with st.form("sign_in"):
                username = st.text_input("Username")
                password = st.text_input("Password", type="password")
                go = st.form_submit_button("Sign in", type="primary")
            if go:
                ok, user = ui.act(login, username, password)
                if ok:
                    st.session_state["user"] = user
                    st.rerun()

        with tab_new:
            st.caption("For patients. Staff accounts are created by an administrator.")
            with st.form("register"):
                full_name = st.text_input("Full name")
                c1, c2 = st.columns(2)
                new_user = c1.text_input("Username", help="3 to 50 characters: letters, digits, . _ -")
                phone = c2.text_input("Phone (optional)")
                c3, c4 = st.columns(2)
                new_pass = c3.text_input("Password", type="password", help="At least 8 characters, with a letter and a digit")
                again = c4.text_input("Repeat password", type="password")
                c5, c6 = st.columns(2)
                dob = c5.date_input("Date of birth", value=None, min_value=date(1900, 1, 1), max_value=date.today())
                gender = c6.selectbox("Gender", ["UNKNOWN", "FEMALE", "MALE", "OTHER"], format_func=str.title)
                email = st.text_input("Email (optional)")
                create = st.form_submit_button("Create account", type="primary")
            if create:
                if new_pass != again:
                    st.error("The two passwords are not the same.")
                else:
                    ok, _ = ui.act(register_patient_account, new_user.strip(), new_pass, full_name,
                                   dob, gender, phone.strip() or None, email.strip() or None)
                    if ok:
                        ui.flash("Account created. You can sign in now.")
                        st.rerun()


# --------------------------------------------------- pages after signing in
def pages_for(role):
    reception = st.Page("views/reception.py", title="Reception desk", icon=":material/support_agent:", url_path="reception")
    doctor = st.Page("views/doctor.py", title="Doctor desk", icon=":material/stethoscope:", url_path="doctor")
    patient = st.Page("views/patient.py", title="My care", icon=":material/calendar_month:", url_path="patient")
    admin = st.Page("views/admin.py", title="Administration", icon=":material/admin_panel_settings:", url_path="admin")
    return {"RECEPTIONIST": [reception], "DOCTOR": [doctor], "PATIENT": [patient], "ADMIN": [admin, reception]}[role]


def signed_in(user):
    page = st.navigation(pages_for(user["role"]))
    with st.sidebar:
        st.markdown(f'<div class="usercard"><div class="uname">{ui.esc(user["full_name"])}</div>'
                    f'<span class="pill pill-teal">{ui.ROLE_LABEL[user["role"]]}</span></div>', unsafe_allow_html=True)
        if st.button("Sign out"):
            st.session_state.clear()
            st.rerun()
    page.run()


user = st.session_state.get("user")
if user is None:
    sign_in_screen()
else:
    signed_in(user)
