# Kitchen AI: test plan

Use this document to test Kitchen AI before the pilot. Each test lists the steps and what should happen. Mark each one **Pass** or **Fail**. For a failure, write what you saw and attach a screenshot (see "Reporting a problem" at the end).

Version under test: Release 1.4 (Phase 7). Last updated 10 Dec 2026.

## Before you start

**App address:** `https://gfb8de5adaa5155-apexa.adb.ap-mumbai-1.oraclecloudapps.com/ords/r/cloudkitchen/kitchen-ai/welcome`

**Devices.** Run every section on a laptop (Chrome or Edge). Then run the sections marked 📱 on an iPhone (Safari) and an Android phone (Chrome).

**Accounts you need**

| Account | Who | Where to get it |
|---|---|---|
| Platform admin | `admin@kitchenai.app` | Password from the person who installed the app |
| Demo kitchen owner | Sunita, Annapurna Home Kitchen | Your current password |
| Demo kitchen staff | Ravi, Annapurna Home Kitchen | Temporary password set by the owner (test 3.3) |
| New test kitchen | Created by you in test 1.3 | You choose it |

**Test data.** Start every name you create with `Test` (for example "Test Tiffins", "Test Coupon"), so it is easy to find and remove afterwards. Use a WhatsApp number you own for customers and partners, because the app opens real WhatsApp chats.

**Expected look on every page**
- Nothing runs off the right edge of the screen, and you never need to scroll sideways (except the order board, which scrolls by column on a phone).
- Labels sit above their fields. Text, icons and numbers never overlap.
- Buttons show one icon, on the left. Selected filters are orange.
- Pop-up windows (add dish, add slot and so on) open and close without errors.

---

## 1. Public pages and sign-up 📱

| # | Steps | Expected result | Pass/Fail |
|---|---|---|---|
| 1.1 | Open the app address. Scroll to the bottom. | Landing page: headline, phone picture, "How it works", features, three price cards, questions, orange band and Privacy/Terms links. On a phone the menu shows only **Sign in** and **Start free trial**. | |
| 1.2 | Tap **See pricing**, then open each question in "Questions kitchens ask". | The page scrolls to the price cards. Each question opens and closes. | |
| 1.3 | Tap **Start free trial**. Fill in all fields with "Test Tiffins", a 14-digit FSSAI number, your mobile and a new email. Pick a plan, switch on "I agree" and tap **Create my kitchen**. | You are signed in to the new kitchen's **Today** page with a "Trial" chip. | |
| 1.4 | Sign out. Repeat 1.3 with mistakes: a 9-digit mobile, a 10-digit FSSAI number, passwords that don't match, "I agree" off, and an email already in use. | Each mistake shows a clear message next to the field. No kitchen is created. | |
| 1.5 | Open **Privacy Policy** and **Terms of Service** from the footer. | Both pages open and show your business details from Platform settings. | |
| 1.6 | On the sign-in page, enter a wrong password, then the right one. | The wrong password is refused with a message. The right one opens **Today**. | |

## 2. Kitchen setup (owner) 📱

Sign in as the test kitchen's owner. The **Get ready to take orders** checklist on Today should tick off each step as you finish it.

| # | Steps | Expected result | Pass/Fail |
|---|---|---|---|
| 2.1 | **Kitchen profile**: add a logo, tagline, address, opening hours and Google review link. Save. | "Changes saved". The checklist ticks **Kitchen profile**. | |
| 2.2 | **Meal slots**: add Breakfast, Lunch and Dinner, each with a cut-off time and delivery window. | Each slot shows as a card with its icon (cup, sun, moon), cut-off and delivery time. | |
| 2.3 | **Delivery areas**: add a society with a delivery charge and minimum order, then two buildings. | The society card shows its buildings as orange tags. | |
| 2.4 | **Categories**: check the four starter categories (Breakfast, Main course, Snacks, Sweets and Drinks); rename one and add one. Then **Menu items**: add 3 dishes with prices and a photo, one veg and one non-veg. | New kitchens start with the four categories, and the Category list in the Dish form shows them. Dishes show the green or red food mark and their price. | |
| 2.5 | **Payments**: switch on UPI and enter a UPI ID. Switch on cash on delivery and set a maximum of 800. Save. | Fields appear and disappear as you flip each switch. "Changes saved". | |
| 2.6 | **Staff**: add a staff member. Note the temporary password shown. | The staff card shows "NEW PASSWORD DUE". | |
| 2.7 | Go back to **Today**. | All setup steps except "Share your menu" and "Take a test order" are ticked. The four number tiles show the icon at the top right, clear of the text. | |

## 3. Daily menu and sharing 📱

| # | Steps | Expected result | Pass/Fail |
|---|---|---|---|
| 3.1 | **Daily menu**: pick today and a slot that is still open. Tap **Add all dishes**, then change one dish's quantity. | Every dish is listed with "x of y left". The page does **not** reload or show a spinner by itself. | |
| 3.2 | Tap **Copy previous day** for tomorrow. | Tomorrow gets the same dishes and quantities. | |
| 3.3 | **Share menu**: choose today, type a WhatsApp group name and tap **Create post**. Then tap **Copy text** and **Share on WhatsApp**. | A preview of the WhatsApp message appears with an order link. Copy text puts the text on the clipboard, and Share opens WhatsApp. | |
| 3.4 | Sign out and sign in as the staff member from 2.6 with the temporary password. | You must set a new password first. Afterwards Staff sees daily pages (Today, Orders, New order, Prep list, Packing list), but not Kitchen setup, Staff, Payment settings, Coupons or Reports. | |

## 4. Orders 📱

| # | Steps | Expected result | Pass/Fail |
|---|---|---|---|
| 4.1 | **New order**: pick the open slot, add 2 dishes with + and -, enter a new customer's mobile, name, society and building. Choose UPI and place the order. | The order opens with a UPI amount ending in paise (for example ₹240.37), a UPI QR code and status "Pending payment". | |
| 4.2 | Try to add more of a dish than is left. | The message "Only N left" appears and the count stops at the limit. | |
| 4.3 | On the order, enter a UTR number and tap to mark the payment for checking. Then confirm the payment. | Status moves to "Payment to verify", then "Confirmed". | |
| 4.4 | **Orders** (board): use the slot, building and payment filters. Move the order forward with its button: Preparing, then In route, then Delivered. | Each filter narrows the cards. The card moves to the next column each time. | |
| 4.5 | Place a cash-on-delivery order above ₹800. | It is refused with a message about the cash limit. | |
| 4.6 | Place a UPI order and leave it unpaid for longer than the time limit (default 30 minutes). Then open Orders. | The order is "Expired" and its portions are back on the menu. | |
| 4.7 | Place and pay for an order, then cancel it. Open **Payments** (board) as the owner and close the refund with a reference. | Cancelling creates a refund to make. Closing it removes it from "Refunds pending". | |
| 4.8 | **Prep list**: open today. | Portions to cook for each dish match the confirmed orders. Tomorrow's pre-orders show below. The print window does **not** open by itself. | |
| 4.9 | **Packing list**: open today, then tap **Print** and **Send route sheet**. | Orders are grouped by society and building. No error box appears when the page opens. Print opens the print window. Send opens WhatsApp with the route text. | |
| 4.10 | **Customers**: open the customer from 4.1. | Shows their orders, total spent and address. The owner sees a delete option, staff do not. | |

## 5. Delivery partners and customer link 📱

| # | Steps | Expected result | Pass/Fail |
|---|---|---|---|
| 5.1 | **Delivery partners**: add a partner with your own WhatsApp number and save. Open the partner again and tap **Send on WhatsApp**. | WhatsApp opens with the partner's private link. | |
| 5.2 | **Deliveries**: assign a building to the partner and send the route sheet. | WhatsApp opens with the route sheet. | |
| 5.3 | Open the partner link on a phone that is **not** signed in. Mark one order picked up, then delivered, then cash collected. | The page works without a login. Each tap updates the order on the board. | |
| 5.4 | Change one character in the partner link and open it. | The message "This delivery link is not valid. Ask the kitchen to send it again.", with no order data shown. | |
| 5.5 | On a delivered order, open the customer link (**Copy customer link**) on a phone that is not signed in. | The customer sees the order steps, the receipt, a UPI pay button (if unpaid) and the star rating. | |
| 5.6 | Rate the order 5 stars. Then rate another order 2 stars. | 5 stars shows the kitchen's Google review link. 2 stars appears on **Today** under "Low ratings to handle". A second rating on the same order is refused. | |

## 6. Coupons, feedback and reports (owner)

| # | Steps | Expected result | Pass/Fail |
|---|---|---|---|
| 6.1 | **Coupons**: create "TEST10", 10% off, minimum order ₹200, maximum discount ₹50, limit 1 per customer. | The coupon appears in the list. | |
| 6.2 | Place an order of ₹300 with TEST10, then a second order for the same customer with TEST10, then an order of ₹150 with TEST10. | First order: ₹30 off. Second order: refused (limit). Third order: refused (below minimum). | |
| 6.3 | **Feedback**: switch between the period and "Show" filters. Record a rating from a phone call. | The tiles and lists update. The recorded rating appears in the list. | |
| 6.4 | **Reports**: switch between Today, 7 days, 30 days and Custom. Hover over (or tap) a bar. Tap **Show as table**. | Charts update for the period. Hovering shows the value. The table shows the same numbers. | |

## 7. Subscription (owner, then admin)

| # | Steps | Expected result | Pass/Fail |
|---|---|---|---|
| 7.1 | As the test kitchen owner, open **Subscription**. Choose a plan, tap **Continue with this plan**, pay or enter a test reference, and tap **I have paid**. | "We are checking your payment". | |
| 7.2 | Sign in as the admin. Open **Platform**, then the payment to check. Tap **Confirm payment**. | The payment moves to confirmed. | |
| 7.3 | Back as the owner, refresh **Subscription**. Open the invoice. | Status Active, new end date, invoice number like KA/2026/0001. The invoice prints or saves as PDF. | |
| 7.4 | Repeat 7.1, and as the admin choose **Not received** with a note. | The owner sees the note and can try again. | |

## 8. Admin console (admin)

| # | Steps | Expected result | Pass/Fail |
|---|---|---|---|
| 8.1 | **Kitchens**: search for "Test", open the test kitchen. Use **Extend validity** and **Add note**. | The new end date and the note show on the kitchen. | |
| 8.2 | **Suspend** the test kitchen. Sign in as its owner, then as its staff member. | The owner sees only **Subscription**, and other pages say access is denied. Staff cannot sign in. | |
| 8.3 | As the admin, **Reactivate** the kitchen. | The owner and staff can use the app again. | |
| 8.4 | **Plans**: open a plan and close it without saving. **Platform settings**: change one value and save. | Saved without errors. | |
| 8.5 | **Pilot**, **System health** and **Audit log**: open each one. | Pilot lists the kitchens with setup progress. System health tiles are green. Audit log shows your settings change and the payment confirmations. | |

## 9. Data separation

| # | Steps | Expected result | Pass/Fail |
|---|---|---|---|
| 9.1 | Signed in as the test kitchen, open Orders, Customers, Menu items and Reports. | None of Annapurna's data appears. | |
| 9.2 | Signed in as Annapurna, open the same pages. | None of the test kitchen's data appears. | |
| 9.3 | Copy the address of an Annapurna order page, sign in as the test kitchen and open that address. | No order data is shown. | |

## 10. Phone checks 📱

| # | Steps | Expected result | Pass/Fail |
|---|---|---|---|
| 10.1 | On an iPhone in Safari, tap into any text field. | The page does not zoom in. | |
| 10.2 | Rotate the phone on Today and Orders. | The layout adjusts with no overlaps. | |
| 10.3 | Android Chrome: menu, then **Add to Home screen**. iPhone Safari: Share, then **Add to Home Screen**. Open it from the home screen. | It opens like an app with the orange Kitchen AI icon. | |
| 10.4 | Open the side menu (three lines, top left) on a phone. | The menu slides in and every link works. | |

## 11. Clean-up

When testing is finished, send the platform admin the name of each test kitchen. The admin removes it with the database tool `tools/remove_kitchen.sql` (dry run first, then delete). Delete test coupons, dishes and customers you added to Annapurna from their own pages.

---

## Reporting a problem

For each failure, send:

1. **Test number** (for example 4.9).
2. **Device and browser** (for example iPhone 14, Safari).
3. **Signed in as** (owner, staff, admin or not signed in).
4. **What you did** and **what you expected**.
5. **What happened**, with a screenshot.
6. **Time** it happened, so the logs can be checked.
