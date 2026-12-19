// deno-fmt-ignore-file
// deno-lint-ignore-file
// This code was bundled using `deno bundle` and it's not recommended to edit it manually

const nodes = [
    null
];
function targetValue(target, what) {
    switch(what){
        case 1:
            return target?.value;
        case 2:
            return target?.checked;
        case 3:
            return target?.selectedIndex;
        case 4:
            return target?.files ? Array.from(target.files, (file)=>URL.createObjectURL(file)).join('\n') : null;
        default:
            return null;
    }
}
let sheet = null;
const encoder = new TextEncoder();
function send(listener, value) {
    const text = value == null ? new Uint8Array(0) : encoder.encode(String(value));
    const message = new Uint8Array(5 + text.length);
    message[0] = 69;
    new DataView(message.buffer).setUint32(1, listener, true);
    message.set(text, 5);
    window.whisk.post(message);
}
const functions = {
    apply (address, count) {
        const op = this.array(Float64Array, address, count);
        let i = 0;
        const text = ()=>{
            const t = this.text(op[i], op[i + 1]);
            i += 2;
            return t;
        };
        while(i < count){
            const operation = op[i];
            const node = op[i + 1];
            i += 2;
            switch(operation){
                case 1:
                    nodes[node] = document.createElement(text());
                    break;
                case 17:
                    nodes[node] = document.createElementNS("http://www.w3.org/2000/svg", text());
                    break;
                case 2:
                    nodes[node] = document.createTextNode(text());
                    break;
                case 4:
                    {
                        const target = nodes[node];
                        if (target.nodeType === 3) target.nodeValue = text();
                        else target.textContent = text();
                        break;
                    }
                case 5:
                    {
                        const name = text();
                        nodes[node].setAttribute(name, text());
                        break;
                    }
                case 6:
                    {
                        const name = text();
                        nodes[node].toggleAttribute(name, op[i++] !== 0);
                        break;
                    }
                case 7:
                    {
                        const name = text();
                        nodes[node][name] = text();
                        break;
                    }
                case 18:
                    {
                        const name = text();
                        nodes[node][name] = op[i++] !== 0;
                        break;
                    }
                case 19:
                    nodes[node].removeAttribute(text());
                    break;
                case 20:
                    {
                        const select = nodes[node], length = op[i++];
                        select.options.length = 0;
                        for(let j = 0; j < length; j++)select.options.add(new Option(text(), j));
                        break;
                    }
                case 8:
                    nodes[node].appendChild(nodes[op[i++]]);
                    break;
                case 9:
                    {
                        const child = nodes[op[i]], after = op[i + 1];
                        i += 2;
                        nodes[node].insertBefore(child, after ? nodes[after].nextSibling : nodes[node].firstChild);
                        break;
                    }
                case 10:
                    nodes[node].remove();
                    break;
                case 11:
                    nodes[node].textContent = '';
                    break;
                case 12:
                    {
                        for(const end = i + node; i < end; i++)nodes[op[i]] = null;
                        break;
                    }
                case 13:
                    {
                        const name = text(), listener = op[i], what = op[i + 1], stop = op[i + 2] !== 0;
                        i += 3;
                        nodes[node].addEventListener(name, (event)=>{
                            if (stop) event.stopPropagation();
                            send(listener, targetValue(event.target, what));
                        });
                        break;
                    }
                case 15:
                    if (!sheet) {
                        sheet = document.createElement('style');
                        document.head.appendChild(sheet);
                    }
                    sheet.append(text());
                    break;
                case 16:
                    nodes[node].classList.add(text());
                    break;
                case 14:
                    document.body.replaceChildren(nodes[node]);
                    window.whisk.startup ??= performance.now() / 1000;
                    break;
                default:
                    throw new Error(`WasmDOM: no operation ${operation} (at ${i - 2} of ${count})`);
            }
        }
    }
};
export { functions as functions };
