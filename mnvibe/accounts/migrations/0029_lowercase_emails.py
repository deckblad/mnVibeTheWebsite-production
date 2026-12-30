from django.db import migrations
from django.db.models.functions import Lower


def lowercase_emails(apps, schema_editor):
    """Addresses imported from Drupal kept their capitals, but allauth lowercases what's typed and looks for an exact
    match, so those members got no password reset email and couldn't sign in by email."""
    User = apps.get_model("accounts", "User")
    EmailAddress = apps.get_model("account", "EmailAddress")
    User.objects.exclude(email=Lower("email")).update(email=Lower("email"))
    EmailAddress.objects.exclude(email=Lower("email")).update(email=Lower("email"))


class Migration(migrations.Migration):

    dependencies = [
        ("accounts", "0028_role_change_emails_off"),
        ("account", "0009_emailaddress_unique_primary_email"),
    ]

    operations = [migrations.RunPython(lowercase_emails, migrations.RunPython.noop)]
