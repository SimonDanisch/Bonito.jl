// The page's side of a Julia that runs in it as WebAssembly and builds its DOM
// (connection/wasm_dom.jl): Bonito's whole browser side for such a session. Julia writes
// down what it does to the DOM and hands it over in batches (`apply`): each operation is
// its number and its operands, as Float64 in the module's memory. A node is a handle that
// Julia gave it, its index in `nodes`; text is the address and the length of its bytes in
// the module's memory (`this.text`). A DOM event goes to Julia as a message
// (`window.whisk.post`): `E`, the listener as a little-endian UInt32, and what the
// listener sends of the event's target, as UTF-8.

// the operations, numbered as `DOMOperation` in wasm_dom.jl
const ELEMENT = 1, TEXTNODE = 2, SETTEXT = 4, SETATTRIBUTE = 5, SETFLAG = 6,
      SETPROPERTY = 7, APPEND = 8, INSERTAFTER = 9, REMOVE = 10, CLEAR = 11, RELEASE = 12,
      LISTEN = 13, MOUNT = 14, STYLE = 15, ADDCLASS = 16, SVG_ELEMENT = 17,
      SETBOOLPROPERTY = 18, REMOVEATTRIBUTE = 19, SETOPTIONS = 20;

const nodes = [null];  // 0 is no node

// What a listener sends of the event's target (`what` of `PageListener` in wasm_dom.jl)
function targetValue(target, what) {
    switch (what) {
        case 1: return target?.value;
        case 2: return target?.checked;
        case 3: return target?.selectedIndex;
        case 4: return target?.files ? Array.from(target.files, (file) => URL.createObjectURL(file)).join('\n') : null;
        default: return null;
    }
}

// the page's style sheet for the rules Julia gives (`STYLE`)
let sheet = null;

const encoder = new TextEncoder();
function send(listener, value) {
    const text = value == null ? new Uint8Array(0) : encoder.encode(String(value));
    const message = new Uint8Array(5 + text.length);
    message[0] = 69;  // 'E'
    new DataView(message.buffer).setUint32(1, listener, true);
    message.set(text, 5);
    window.whisk.post(message);
}

export const functions = {
    // carry out the `count` numbers of operations at `address`
    apply(address, count) {
        const op = this.array(Float64Array, address, count);
        let i = 0;
        const text = () => { const t = this.text(op[i], op[i + 1]); i += 2; return t; };
        while (i < count) {
            const operation = op[i];
            const node = op[i + 1];
            i += 2;
            switch (operation) {
                case ELEMENT: nodes[node] = document.createElement(text()); break;
                case SVG_ELEMENT: nodes[node] = document.createElementNS("http://www.w3.org/2000/svg", text()); break;
                case TEXTNODE: nodes[node] = document.createTextNode(text()); break;
                // a text node's value, or an element's text
                case SETTEXT: {
                    const target = nodes[node];
                    if (target.nodeType === 3) target.nodeValue = text();
                    else target.textContent = text();
                    break;
                }
                case SETATTRIBUTE: { const name = text(); nodes[node].setAttribute(name, text()); break; }
                // a boolean attribute (`disabled`, `checked`): there or not
                case SETFLAG: { const name = text(); nodes[node].toggleAttribute(name, op[i++] !== 0); break; }
                // a property of the element (`value` of an input), which the attribute only starts with
                case SETPROPERTY: { const name = text(); nodes[node][name] = text(); break; }
                case SETBOOLPROPERTY: { const name = text(); nodes[node][name] = op[i++] !== 0; break; }
                case REMOVEATTRIBUTE: nodes[node].removeAttribute(text()); break;
                case SETOPTIONS: {
                    const select = nodes[node], length = op[i++];
                    select.options.length = 0;
                    for (let j = 0; j < length; j++) select.options.add(new Option(text(), j));
                    break;
                }
                case APPEND: nodes[node].appendChild(nodes[op[i++]]); break;
                // a node into `node` right after `after`, first for 0: where a keyed list puts an item
                case INSERTAFTER: {
                    const child = nodes[op[i]], after = op[i + 1];
                    i += 2;
                    nodes[node].insertBefore(child, after ? nodes[after].nextSibling : nodes[node].firstChild);
                    break;
                }
                case REMOVE: nodes[node].remove(); break;
                case CLEAR: nodes[node].textContent = ''; break;
                // `node` is the number of handles that follow, which the page forgets
                case RELEASE: {
                    for (const end = i + node; i < end; i++) nodes[op[i]] = null;
                    break;
                }
                case LISTEN: {
                    const name = text(), listener = op[i], what = op[i + 1], stop = op[i + 2] !== 0;
                    i += 3;
                    nodes[node].addEventListener(name, (event) => {
                        if (stop) event.stopPropagation();
                        send(listener, targetValue(event.target, what));
                    });
                    break;
                }
                case STYLE:
                    if (!sheet) {
                        sheet = document.createElement('style');
                        document.head.appendChild(sheet);
                    }
                    sheet.append(text());
                    break;
                case ADDCLASS: nodes[node].classList.add(text()); break;
                // the page shows `node` in place of the still copy it started with
                case MOUNT:
                    document.body.replaceChildren(nodes[node]);
                    window.whisk.startup ??= performance.now() / 1000;
                    break;
                default:
                    throw new Error(`WasmDOM: no operation ${operation} (at ${i - 2} of ${count})`);
            }
        }
    },
};
