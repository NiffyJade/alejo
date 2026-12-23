// Alejo's WhatsApp payment page: shows what the guest is paying for, opens Flutterwave's popup with the hotel's PUBLIC key,
// then waits for the booking to be confirmed (the confirmation itself comes from Flutterwave's webhook, never from this page).
(function () {
  var API = "https://uavlejanscnsvjdxfslh.supabase.co/functions/v1/wa-pay";
  var sheet = document.getElementById("sheet");
  var ref = new URLSearchParams(location.search).get("ref") || "";
  var el = function (tag, attrs, text) { var e = document.createElement(tag); for (var k in attrs || {}) e.setAttribute(k, attrs[k]); if (text != null) e.textContent = text; return e; };
  var money = function (n) { return "₦" + Math.round(Number(n)).toString().replace(/\B(?=(\d{3})+(?!\d))/g, ","); };
  function show() { sheet.textContent = ""; Array.prototype.slice.call(arguments).forEach(function (n) { sheet.appendChild(n); }); }
  function head(o) { return [el("h1", {}, "Pay for your stay"), el("p", { "class": "hotel" }, o.hotel)]; }
  function whatsapp(o, label) { return el("a", { "class": "btn quiet", href: o.wa_link }, label || "Back to WhatsApp"); }
  function problem(text) { show(el("h1", {}, "Pay for your stay"), el("p", { "class": "msg bad" }, text)); }

  function fetchOrder() { return fetch(API + "?ref=" + encodeURIComponent(ref), { cache: "no-store" }).then(function (r) { return r.json().catch(function () { return { ok: false, reason: "unknown" }; }); }); }

  function done(o) {
    show.apply(null, head(o).concat([el("p", { "class": "msg ok" }, "Payment received. Your booking is confirmed. We have sent the details to you on WhatsApp."), whatsapp(o)]));
  }
  function waitForBooking(o) {
    show.apply(null, head(o).concat([el("p", { "class": "note" }, "Payment received. Confirming your booking…")]));
    var tries = 0;
    (function poll() {
      fetchOrder().then(function (r) {
        if (r && r.status === "booked") return done(o);
        if (r && r.status === "failed") return show.apply(null, head(o).concat([el("p", { "class": "msg bad" }, "We received your payment but could not complete the booking. The front desk will contact you on WhatsApp shortly."), whatsapp(o)]));
        if (++tries >= 20) return show.apply(null, head(o).concat([el("p", { "class": "msg ok" }, "Thank you. Your payment is being confirmed. You will get a WhatsApp message in a moment."), whatsapp(o)]));
        setTimeout(poll, 3000);
      }).catch(function () { setTimeout(poll, 3000); });
    })();
  }
  function pay(o, button, email) {
    button.disabled = true;
    var s = document.createElement("script");
    s.src = "https://checkout.flutterwave.com/v3.js";
    s.onerror = function () { button.disabled = false; problem("The payment window could not load. Check your connection and try again."); };
    s.onload = function () {
      window.FlutterwaveCheckout({
        public_key: o.public_key, tx_ref: ref, amount: o.amount, currency: o.currency, payment_options: "card,banktransfer,ussd",
        customer: { email: email || ("guest+" + o.phone.replace(/\D/g, "") + "@alejo-nine.vercel.app"), name: o.name, phone_number: o.phone },
        customizations: { title: o.hotel, description: (o.what + ", " + o.when).slice(0, 100) },
        callback: function (data) { if (data && (data.status === "successful" || data.status === "completed")) waitForBooking(o); else button.disabled = false; },
        onclose: function () { button.disabled = false; },
      });
    };
    document.head.appendChild(s);
  }
  function render(o) {
    if (!o.ok) return problem(o.reason === "not_set_up" ? "Online payment is not set up for this booking. Please message the hotel on WhatsApp." : "This payment link is not valid. Please go back to WhatsApp and ask for a new one.");
    if (o.status === "booked") return done(o);
    if (o.status === "expired") return show.apply(null, head(o).concat([el("p", { "class": "msg bad" }, "This payment link has expired and the room is no longer held. Go back to WhatsApp and ask for a new one."), whatsapp(o)]));
    if (o.status !== "awaiting") return show.apply(null, head(o).concat([el("p", { "class": "msg bad" }, "This booking can no longer be paid here. Please message the hotel on WhatsApp."), whatsapp(o)]));
    var dl = el("dl");
    [["Room", o.what], ["Dates", o.when], ["Name", o.name]].forEach(function (r) { var d = el("div"); d.appendChild(el("dt", {}, r[0])); d.appendChild(el("dd", {}, r[1])); dl.appendChild(d); });
    var total = el("p", { "class": "total" }); total.appendChild(el("span", {}, "Total")); total.appendChild(el("b", {}, money(o.amount)));
    var lab = el("label", { "for": "email" }, "Email for your receipt (optional)");
    var email = el("input", { id: "email", type: "email", autocomplete: "email", inputmode: "email", placeholder: "you@example.com" });
    var button = el("button", { type: "button" }, "Pay " + money(o.amount));
    button.addEventListener("click", function () { pay(o, button, email.value.trim()); });
    show.apply(null, head(o).concat([dl, total, lab, email, button, el("p", { "class": "small" }, "Pay by card, bank transfer or USSD. Secure payment by Flutterwave. Your room is held for 30 minutes from when the link was sent.")]));
  }
  if (!ref) return problem("This payment link is not valid. Please go back to WhatsApp and ask for a new one.");
  fetchOrder().then(render).catch(function () { problem("We could not load your booking. Check your connection and try again."); });
})();
