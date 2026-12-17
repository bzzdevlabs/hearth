def paginate(items, page, per_page):
    if per_page < 1:
        raise ValueError("per_page must be >= 1")
    total = len(items)
    pages = max(1, -(-total // per_page))
    if page < 1 or page > pages:
        raise ValueError("page out of range")
    start = (page - 1) * per_page
    return {"items": items[start:start + per_page], "page": page, "per_page": per_page, "total": total,
            "pages": pages, "has_prev": page > 1, "has_next": page < pages}
