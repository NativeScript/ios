onerror = function () {
    throw new Error("thrown by scope onerror");
};
onmessage = function (event) {
    postMessage(event.data);
};
Promise.reject(new Error("original rejection"));
