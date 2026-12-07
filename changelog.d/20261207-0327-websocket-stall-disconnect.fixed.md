WebSocket connections tolerate longer backend stalls

CyDo sends a ping after one minute without incoming traffic and gives the connection nine minutes to respond. This reduces reconnects when the backend is briefly unable to read incoming traffic. Backend logs include the disconnect type and reason.
