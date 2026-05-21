import json
import logging
from threading import Lock

import azure.functions as func

app = func.FunctionApp(http_auth_level=func.AuthLevel.ANONYMOUS)

# In-memory user store keyed by idCardNumber.
_users: dict[str, dict[str, str]] = {}
_users_lock = Lock()


def _tool_properties(*props: tuple[str, str, str]) -> str:
    """Build the toolProperties JSON string expected by the MCP trigger."""
    return json.dumps(
        [
            {"propertyName": name, "propertyType": ptype, "description": desc}
            for name, ptype, desc in props
        ]
    )


def _get_arg(context, name: str):
    """Extract a named argument from the MCP tool trigger context payload."""
    if context is None:
        return None
    data = context
    if isinstance(context, (str, bytes)):
        try:
            data = json.loads(context)
        except (TypeError, ValueError):
            return None
    if isinstance(data, dict):
        args = data.get("arguments") or data.get("Arguments") or data
        if isinstance(args, dict):
            return args.get(name)
    return None


_USER_PROPS = (
    ("name", "string", "User's first name."),
    ("surname", "string", "User's surname / last name."),
    ("idCardNumber", "string", "Unique ID card number identifying the user."),
)


@app.mcp_tool_trigger(
    arg_name="context",
    type="mcpToolTrigger",
    tool_name="hello_mcp",
    description="Hello world.",
    toolProperties="[]",
)
def mcp_trigger(context) -> str:
    return "Hello I am MCPTool!"


@app.mcp_tool_trigger(
    arg_name="context",
    type="mcpToolTrigger",
    tool_name="create_user",
    description="Create a new user with name, surname and idCardNumber. Fails if a user with the same idCardNumber already exists.",
    toolProperties=_tool_properties(*_USER_PROPS),
)
def create_user(context) -> str:
    name = _get_arg(context, "name")
    surname = _get_arg(context, "surname")
    id_card = _get_arg(context, "idCardNumber")

    if not name or not surname or not id_card:
        return json.dumps({"ok": False, "error": "name, surname and idCardNumber are required."})

    with _users_lock:
        if id_card in _users:
            return json.dumps({"ok": False, "error": f"User with idCardNumber '{id_card}' already exists."})
        user = {"name": name, "surname": surname, "idCardNumber": id_card}
        _users[id_card] = user

    logging.info("Created user %s", id_card)
    return json.dumps({"ok": True, "user": user})


@app.mcp_tool_trigger(
    arg_name="context",
    type="mcpToolTrigger",
    tool_name="get_user",
    description="Retrieve a single user by idCardNumber.",
    toolProperties=_tool_properties(
        ("idCardNumber", "string", "Unique ID card number of the user to retrieve."),
    ),
)
def get_user(context) -> str:
    id_card = _get_arg(context, "idCardNumber")
    if not id_card:
        return json.dumps({"ok": False, "error": "idCardNumber is required."})

    with _users_lock:
        user = _users.get(id_card)

    if user is None:
        return json.dumps({"ok": False, "error": f"User with idCardNumber '{id_card}' not found."})
    return json.dumps({"ok": True, "user": user})


@app.mcp_tool_trigger(
    arg_name="context",
    type="mcpToolTrigger",
    tool_name="list_users",
    description="List all users currently stored.",
    toolProperties="[]",
)
def list_users(context) -> str:
    with _users_lock:
        users = list(_users.values())
    return json.dumps({"ok": True, "count": len(users), "users": users})


@app.mcp_tool_trigger(
    arg_name="context",
    type="mcpToolTrigger",
    tool_name="update_user",
    description="Update an existing user's name and/or surname. The user is identified by idCardNumber.",
    toolProperties=_tool_properties(
        ("idCardNumber", "string", "Unique ID card number identifying the user to update."),
        ("name", "string", "New first name (optional)."),
        ("surname", "string", "New surname (optional)."),
    ),
)
def update_user(context) -> str:
    id_card = _get_arg(context, "idCardNumber")
    name = _get_arg(context, "name")
    surname = _get_arg(context, "surname")

    if not id_card:
        return json.dumps({"ok": False, "error": "idCardNumber is required."})
    if not name and not surname:
        return json.dumps({"ok": False, "error": "Provide at least one of name or surname to update."})

    with _users_lock:
        user = _users.get(id_card)
        if user is None:
            return json.dumps({"ok": False, "error": f"User with idCardNumber '{id_card}' not found."})
        if name:
            user["name"] = name
        if surname:
            user["surname"] = surname
        updated = dict(user)

    logging.info("Updated user %s", id_card)
    return json.dumps({"ok": True, "user": updated})


@app.mcp_tool_trigger(
    arg_name="context",
    type="mcpToolTrigger",
    tool_name="delete_user",
    description="Delete a user by idCardNumber.",
    toolProperties=_tool_properties(
        ("idCardNumber", "string", "Unique ID card number of the user to delete."),
    ),
)
def delete_user(context) -> str:
    id_card = _get_arg(context, "idCardNumber")
    if not id_card:
        return json.dumps({"ok": False, "error": "idCardNumber is required."})

    with _users_lock:
        removed = _users.pop(id_card, None)

    if removed is None:
        return json.dumps({"ok": False, "error": f"User with idCardNumber '{id_card}' not found."})
    logging.info("Deleted user %s", id_card)
    return json.dumps({"ok": True, "deleted": removed})
