"""Generate deterministic synthetic sales without introducing real customer data."""

import json
from datetime import datetime, timedelta
from pathlib import Path


def generate_sales(output: Path, rows: int):
    """Write USD JSON Lines snapshots; repeated generation intentionally reproduces keys."""
    if rows < 1:
        raise ValueError("rows must be positive")
    start = datetime(2025, 1, 1)  # Naive ISO timestamps follow the project's UTC-without-offset contract.
    with output.open("w", encoding="utf-8", newline="\n") as stream:
        for index in range(rows):
            customer = index % 100 + 1
            product = index % 20 + 1
            timestamp = (start + timedelta(minutes=index)).isoformat()
            stream.write(json.dumps({
                "order_id": f"ORD-{index // 3 + 1:09d}",  # Three lines per synthetic order.
                "line_id": index % 3 + 1,
                "order_timestamp": timestamp,
                "customer_id": customer,
                "customer_name": f"Customer {customer}",
                "customer_region": ("East", "West", "North", "South")[customer % 4],
                "product_id": product,
                "product_name": f"Product {product}",
                "category": ("Home", "Office", "Outdoor", "Technology")[product % 4],
                "quantity": index % 5 + 1,
                "unit_price": f"{product * 10}.00",  # Decimal strings avoid binary float rounding.
                "discount_amount": "1.00",
                "updated_at": timestamp,
            }) + "\n")
