// Apply Bonito's keyed child operations to the mounted DOM.
class KeyedList {
    #container;
    #byKey = new Map();

    constructor(container) {
        this.#container = container;
    }

    insertItem(key, after_key, elem) {
        if (!elem) return;
        const ref = after_key != null ? this.#byKey.get(after_key) : null;
        const before = ref ? ref.nextSibling : this.#container.firstChild;
        this.#container.insertBefore(elem, before);
        this.#byKey.set(key, elem);
    }

    removeItem(key) {
        const node = this.#byKey.get(key);
        if (!node) return;
        node.remove();
        this.#byKey.delete(key);
    }

    moveItem(key, after_key) {
        const node = this.#byKey.get(key);
        if (!node) return;
        const ref = after_key != null ? this.#byKey.get(after_key) : null;
        const before = ref ? ref.nextSibling : this.#container.firstChild;
        // Atomic reorder; falls back to a subsession-status defer that
        // keeps the cleanup observer from tearing down the moving subtree.
        window.Bonito.Sessions.move_dom_node(node, this.#container, before);
    }

    applyBatch(batch) {
        if (!Array.isArray(batch)) return;
        for (const op of batch) {
            if (!op || !op.type) continue;
            switch (op.type) {
                case 'remove': this.removeItem(op.key); break;
                case 'move':   this.moveItem(op.key, op.after_key); break;
            }
        }
    }

    keys() { return [...this.#byKey.keys()]; }
    size() { return this.#byKey.size; }
}

// Replay operations in order, including ones sent while the module was loading.
export function attach(container) {
    const pending = container.bonitoKeyedList.pending;
    const list = new KeyedList(container);
    container.bonitoKeyedList = list;
    for (const apply of pending) apply(list);
    return list;
}
