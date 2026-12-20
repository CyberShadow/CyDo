import { startInProcess } from "./highlightEngine";
import { serveTokenRequests } from "./highlightWorkerServer";

startInProcess();
serveTokenRequests(self);
