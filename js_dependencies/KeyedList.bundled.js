// deno-fmt-ignore-file
// deno-lint-ignore-file
// This code was bundled using `deno bundle` and it's not recommended to edit it manually

class KeyedList {
    #container;
    #byToken = new Map();
    #wanted = new Set();
    #order = [];
    #serial = 0;
    constructor(container, layout){
        this.#container = container;
        layout.on((state)=>this.#setLayout(state));
        this.#setLayout(layout.value);
    }
    insertItem(token, elem) {
        if (!elem) return;
        if (this.#byToken.get(token) === elem) return;
        if (token <= this.#serial && !this.#wanted.has(token) || this.#byToken.has(token)) {
            this.#discard(elem);
            return;
        }
        this.#byToken.set(token, elem);
        if (this.#wanted.has(token)) this.#placeItems();
    }
    #discard(node) {
        node.remove();
        if (node.id) window.Bonito.send_close_session(node.id, "delete");
    }
    #setLayout([serial, order]) {
        this.#serial = serial;
        this.#order = order;
        this.#wanted = new Set(order);
        for (const [token, node] of this.#byToken){
            if (token <= serial && !this.#wanted.has(token)) {
                this.#byToken.delete(token);
                this.#discard(node);
            }
        }
        this.#placeItems();
    }
    #placeItems() {
        let previous = null;
        for (const token of this.#order){
            const node = this.#byToken.get(token);
            if (!node) continue;
            const before = previous ? previous.nextSibling : this.#container.firstChild;
            if (node !== before) {
                if (node.parentNode === this.#container) {
                    window.Bonito.Sessions.move_dom_node(node, this.#container, before);
                } else {
                    this.#container.insertBefore(node, before);
                }
            }
            previous = node;
        }
    }
}
function attach(container, layout) {
    const pending = container.bonitoKeyedList?.pending ?? [];
    const list = new KeyedList(container, layout);
    container.bonitoKeyedList = list;
    for (const { token , elem  } of pending)list.insertItem(token, elem);
    return list;
}
export { attach as attach };
