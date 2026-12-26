"""main_menu.py - how MiSTer's main program walks a core's menu text (Main_MiSTer menu.cpp, MENU_GENERIC_MAIN2
and user_io_get_confstr): the lines it draws on a page, and the item it takes for the line one chooses.
It does the two by two counts of its own: when drawing it counts the lines of the kinds it knows, when
choosing it counts every item that begins with a letter. A text is right when both give the same item
for every line (in_step). For tests/test_osd_lines.py, fpga/mkconfstr.py's own check stands beside it."""


def items(text):
    """The items main reads from item 2 on: it stops at the text's end and at an empty item."""
    out = []
    for item in text.split(';')[2:]:
        if not item:
            break
        out.append(item)
    return out


def _walk(item, page, mask):
    """An item as both loops see it: (its text behind the marks, hidden, on this page)."""
    p, hidden, inpage = item, False, not page
    if p != 'DIP' and not p.startswith('DEFMRA,'):
        while p[:1] in ('H', 'h', 'D', 'd') and len(p) > 2:
            n = '0123456789ABCDEFGHIJKLMNOPQRSTUV'.find(p[1:2])
            flag = n >= 0 and bool(mask >> n & 1)
            if p[0] == 'H':
                hidden |= flag
            if p[0] == 'h':
                hidden |= not flag
            p = p[2:]
    if p[:1] == 'P' and p[2:3] != ',':
        n = ord(p[1:2] or '0') - 48
        if page and page == n:
            inpage = True
        if not page and n:
            inpage = False
        p = p[2:]
    return p, hidden, inpage


def drawn(text, page=0, mask=0):
    """The page's lines as main draws them: (item, True when the line can be chosen)."""
    out = []
    for item in items(text):
        if item == 'DIP':
            continue
        p, hidden, inpage = _walk(item, page, mask)
        if hidden or not inpage:
            continue
        if p[:1] in ('P', 'F', 'S', 'T', 'R', 't', 'r', 'O', 'o'):
            out.append((item, True))
        elif p[:1] == '-':
            out.append((item, False))
    return out


def chosen(text, line, page=0, mask=0):
    """The item main takes for the page's line number `line` (counted over the lines one can choose), or None."""
    entry = 0
    for item in items(text):
        p, hidden, inpage = _walk(item, page, mask)
        if item == 'DIP':
            hidden = True
        if not inpage or hidden or p[:1] < 'A' or p[:1] == 'f':
            continue
        if entry == line:
            return item
        entry += 1
    return None


def pages(text):
    """The numbers of the pages the text opens."""
    out = []
    for item in items(text):
        p = _walk(item, 0, 0)[0]
        if item[:1] != '-' and 'P' in item[:6]:
            q = item
            while q[:1] in ('H', 'h', 'D', 'd') and len(q) > 2:
                q = q[2:]
            if q[:1] == 'P' and q[2:3] == ',' and q[1:2].isdigit() and int(q[1]) not in out:
                out.append(int(q[1]))
    return out


def in_step(text, masks=(0, 1, 2, 3)):
    """None when main takes the item it drew for every line of every page, else what is out of step."""
    for mask in masks:
        for page in [0] + pages(text):
            lines = [item for item, can in drawn(text, page, mask) if can]
            for n, item in enumerate(lines):
                got = chosen(text, n, page, mask)
                if got != item:
                    return 'page %d, line %d (mask %d): drawn "%s", taken "%s"' % (page, n, mask, item[:24], (got or 'nothing')[:24])
    return None
