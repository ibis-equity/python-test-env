"""Split Redshift SQL without splitting quoted procedure bodies."""

import re


def split_statements(text: str) -> list[str]:
    """Split top-level semicolons with a lexical state machine, not a full SQL parser."""
    statements = []
    start = index = 0
    quote = None
    dollar = None
    line_comment = False
    block_depth = 0  # Nested block comments must not expose internal semicolons.
    while index < len(text):
        char = text[index]
        pair = text[index:index + 2]
        if line_comment:
            line_comment = char != "\n"
        elif block_depth:
            if pair == "/*":
                block_depth += 1
                index += 1
            elif pair == "*/":
                block_depth -= 1
                index += 1
        elif dollar:
            if text.startswith(dollar, index):
                index += len(dollar) - 1  # The loop's final increment consumes the last character.
                dollar = None
        elif quote:
            if char == quote:
                if index + 1 < len(text) and text[index + 1] == quote:
                    index += 1  # Doubled quote characters escape quotes inside SQL strings/identifiers.
                else:
                    quote = None
        elif pair == "--":
            line_comment = True
            index += 1
        elif pair == "/*":
            block_depth = 1
            index += 1
        elif char in {"'", '"'}:
            quote = char
        elif char == "$":
            # Preserve entire dollar-quoted procedure bodies, including their internal statements.
            match = re.match(r"\$(?:[A-Za-z_][A-Za-z_0-9]*)?\$", text[index:])
            if match:
                dollar = match.group()
                index += len(dollar) - 1
        elif char == ";":  # Reached only outside all quote and comment states.
            statement = text[start:index].strip()
            if statement:
                statements.append(statement)
            start = index + 1
        index += 1
    if quote or dollar or block_depth:
        raise ValueError("Unterminated SQL quote or block comment")
    tail = text[start:].strip()
    # Do not submit a trailing comment-only fragment as an executable Data API statement.
    if tail and re.sub(r"--[^\n]*|/\*.*?\*/", "", tail, flags=re.S).strip():
        statements.append(tail)
    return statements
